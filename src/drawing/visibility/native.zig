//! Native domains stay borrowed for the duration of the solve. The
//! subdivision stack carries indices and certified parameter intervals.
//! Each workspace is reused across local arrangements.
const std = @import("std");
const g = @import("../geometry.zig");
const Ribbon = @import("../pen/Ribbon.zig");
const Lift = @import("../path/Lift.zig");
const Visibility = @import("../Visibility.zig");
const Chart = @import("native/Chart.zig");
const Cell = @import("native/Cell.zig");
const Arrangement = @import("native/Arrangement.zig");
const Boundary = @import("native/Boundary.zig");
const Solver = @import("native/Solver.zig");
const Allocator = std.mem.Allocator;

test {
    _ = @import("../tests/visibility/native/events.zig");
    _ = @import("../tests/visibility/native/incidence.zig");
    _ = @import("../tests/visibility/native/continuation.zig");
    _ = @import("../tests/visibility/native/joint.zig");
    _ = @import("../tests/visibility/native/merge.zig");
    _ = @import("../tests/visibility/native/support.zig");
}

pub fn solve(a: Allocator, r: *const Ribbon, lift: *const Lift, options: Visibility.Options, policy: Visibility.Policy) !Visibility.Result {
    var ctx: Chart.Context = .{ .ribbon = r, .lift = lift, .remaining = options.max_work, .max_depth = options.max_depth };
    // Only the ordered boundary, its clip frame and the surviving
    // owners outlive subdivision. Release the branch index, charts,
    // arrangement and seam storage before allocating output paths.
    var boundary: Boundary = .{};
    defer boundary.deinit(a);
    var survivors: ?[]bool = null;
    defer if (survivors) |seen| a.free(seen);
    var frame: ?g.BBox = null;
    {
        var branches = try Ribbon.Branches.init(a, r, options.max_depth, options.max_branches, &ctx.remaining);
        defer branches.deinit();
        var solver: Solver = .{ .cell = .{ .a = a, .ctx = &ctx, .policy = policy }, .options = options, .branches = &branches };
        defer solver.deinit();
        // Freeze the host's concurrency limit once for the entire tree.
        solver.options.workers.jobs = options.workers.limit(std.math.maxInt(usize));
        if (options.output == .stroke_clips) {
            const seen = try a.alloc(bool, r.widths.len);
            @memset(seen, false);
            solver.cell.stencil = .{ .seen = seen };
            try solver.cell.stencil.?.discover(&solver.cell, &branches);
        }
        try solver.seeds.ensureUnusedCapacity(a, r.patches.len);
        for (r.patches, 0..) |p, i| {
            solver.seeds.appendAssumeCapacity(.{ .patch = @intCast(i), .t = p.t });
        }
        if (branches.bounds) |bbox| {
            const guard = @max(bbox.width(), bbox.height()) / 8;
            const outer = bbox.expanded(guard);
            if (!outer.min.isFinite() or !outer.max.isFinite() or !(outer.min.x < bbox.min.x and outer.min.y < bbox.min.y and outer.max.x > bbox.max.x and outer.max.y > bbox.max.y)) return error.PrecisionRange;
            try solver.visit(outer, 0, r.patches.len, 0);
            frame = outer;
        }
        std.mem.swap(Boundary, &boundary, &solver.boundary);
        if (solver.cell.stencil) |*stencil| std.mem.swap(?[]bool, &survivors, &stencil.seen);
    }
    ctx.stats.fragments = boundary.vertices;
    var result = Visibility.Result{ .allocator = a, .paths = try boundary.paths(a, r.widths.len), .stats = ctx.stats };
    errdefer result.deinit();
    if (survivors) |seen| {
        // Positive winding marks removed ink. One clockwise enclosing
        // contour complements it under the native nonzero fill rule.
        for (result.paths, seen) |*path, alive| {
            if (!alive) {
                path.deinit();
                path.* = .init(a);
                continue;
            }
            const box = frame.?;
            try path.moveTo(box.min);
            try path.lineTo(.{ .x = box.min.x, .y = box.max.y });
            try path.lineTo(box.max);
            try path.lineTo(.{ .x = box.max.x, .y = box.min.y });
            try path.close();
        }
    }
    return result;
}

test "visibility separates disjoint source windows without creating caps at branch cuts" {
    const a = std.testing.allocator;
    const Path = @import("../path/Path.zig");
    const Measure = @import("../path/Measure.zig");
    const loop = @import("../tests/path/crossings/testing.zig").loop;
    var path = try Path.fromCubics(a, &.{loop}, false);
    defer path.deinit();
    var m = try Measure.init(a, path, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .width = 0.25 }}, 0.125, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
    var branches = try Ribbon.Branches.init(a, &r, ctx.max_depth, 1024, &ctx.remaining);
    defer branches.deinit();
    var solver: Solver = .{ .cell = .{ .a = a, .ctx = &ctx, .policy = .{} }, .options = .{}, .branches = &branches };
    defer solver.deinit();
    const seed: Chart = .{ .patch = 0, .t = r.patches[0].t };
    const center = loop.at(0.25);
    const point: g.BBox = .{ .min = center, .max = center };
    try solver.retain(seed, point.expanded(100));
    try std.testing.expectEqualSlices(Chart, &.{seed}, solver.seeds.items);
    solver.seeds.clearRetainingCapacity();
    const box = point.expanded(0.0001);
    try solver.retain(seed, box);
    try std.testing.expectEqual(2, solver.seeds.items.len);
    try std.testing.expect(solver.seeds.items[0].t.high < solver.seeds.items[1].t.low);
    for (solver.seeds.items, [_]f64{ 0.25, 0.75 }) |s, t| {
        try std.testing.expectEqual(seed.patch, s.patch);
        try std.testing.expect(s.t.low < t and t < s.t.high);
    }
    try solver.cell.build(box, solver.seeds.items);
    try std.testing.expectEqual(2, solver.cell.views.items.len);
    for (solver.cell.views.items) |v| {
        try std.testing.expect(v.gates()[0] == null and v.gates()[1] == null);
    }
}

test "visibility traces a simple fold by the critical normal equation" {
    // C(t) = (3t,3t²). At t=1/2 the evolute passes through
    // (-1.5,3.75). Along y=3.75 there are zero normals to its
    // left and two to its right, both within lateral reach.
    const a = std.testing.allocator;
    const Path = @import("../path/Path.zig");
    const Measure = @import("../path/Measure.zig");
    const c = g.Cubic{ .p0 = .zero, .p1 = .{ .x = 1, .y = 0 }, .p2 = .{ .x = 2, .y = 1 }, .p3 = .{ .x = 3, .y = 3 } };
    var path = try Path.fromCubics(a, &.{c}, false);
    defer path.deinit();
    var m = try Measure.init(a, path, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .width = 12 }}, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
    var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{} };
    defer cell.deinit();
    const box = g.BBox{ .min = .{ .x = -1.502, .y = 3.749 }, .max = .{ .x = -1.498, .y = 3.751 } };
    try cell.build(box, &.{.{ .patch = 0, .t = r.patches[0].t }});
    try std.testing.expectEqual(1, cell.cuts.items.len);
    try std.testing.expect(cell.cuts.items[0].support == .fold);
    try std.testing.expect((try cell.fieldAt(0, .point(.{ .x = -1.501, .y = 3.75 }), .differential)).value.high < 0);
    try std.testing.expect((try cell.fieldAt(0, .point(.{ .x = -1.499, .y = 3.75 }), .differential)).value.low > 0);
    var arr = Arrangement{};
    defer arr.deinit(a);
    var boundary = Boundary{};
    defer boundary.deinit(a);
    try arr.resolve(&cell, box, .{ .tolerance = 0.0001 }, &boundary);
    try std.testing.expectEqual(1, boundary.edges.items.len);
    try std.testing.expectEqual(2, ctx.stats.joint_fold_exits);
    for (arr.exits.items) |e| try std.testing.expect(arr.frontier.solution(e) != null);
}

test "visibility coincident opposite traversals keep one winner over the periodic seam" {
    const a = std.testing.allocator;
    const Path = @import("../path/Path.zig");
    const Measure = @import("../path/Measure.zig");
    var p = try Path.circle(a, .zero, 4);
    defer p.deinit();
    var q = try p.reverse(a);
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{}, .{} }, 0, .{});
    defer r.deinit();
    var v = try Visibility.certify(a, &r, &z, .{ .tolerance = 0.01 }, .{});
    defer v.deinit();
    try std.testing.expectEqual(0, v.paths[0].segments.len);
    try std.testing.expectApproxEqAbs(8 * std.math.pi, @abs(v.paths[1].signedArea()), 0.05);
}

test "visibility coincident affine depth fields use painter order throughout the common domain" {
    const a = std.testing.allocator;
    const Path = @import("../path/Path.zig");
    const Measure = @import("../path/Measure.zig");
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.zero);
    try p.lineTo(.{ .x = 6, .y = 8 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{ m, m }, &.{
        .{ .{ .path = 0, .contour = 0, .time = 0.25 }, .{ .path = 1, .contour = 0, .time = 0.75 } },
        .{ .{ .path = 1, .contour = 0, .time = 0.25 }, .{ .path = 0, .contour = 0, .time = 0.75 } },
    });
    defer l.deinit();
    const z = Lift{ .layout = &l, .levels = &.{ 0.5, -0.5, 0.5, -0.5 }, .stats = .{} };
    var r = try Ribbon.init(a, &l, &.{ .{}, .{} }, 0, .{});
    defer r.deinit();
    var v = try Visibility.certify(a, &r, &z, .{}, .{});
    defer v.deinit();
    try std.testing.expectEqual(0, v.paths[0].segments.len);
    try std.testing.expectApproxEqAbs(10, @abs(v.paths[1].signedArea()), 0.01);
}

test "visibility labels a junction across a machine word boundary" {
    // Each butt end contributes one different section through the origin.
    // Their union has just one exposed sector despite all 66 exits.
    const a = std.testing.allocator;
    const Path = @import("../path/Path.zig");
    const Measure = @import("../path/Measure.zig");
    var p = Path.init(a);
    defer p.deinit();
    for (1..34) |i| {
        try p.moveTo(.zero);
        try p.lineTo(.{ .x = 64, .y = @floatFromInt(i) });
    }
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var l = try Lift.Layout.init(a, &.{m}, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{.{ .cap = .butt }}, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
    var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{} };
    defer cell.deinit();
    const box = g.BBox{ .min = .{ .x = -0.001, .y = -0.001 }, .max = .{ .x = 0.001, .y = 0.001 } };
    var seeds: [33]Chart = undefined;
    for (&seeds, r.patches, 0..) |*seed, patch, i| seed.* = .{ .patch = @intCast(i), .t = patch.t };
    try cell.build(box, &seeds);
    var arr = Arrangement{};
    defer arr.deinit(a);
    var boundary = Boundary{};
    defer boundary.deinit(a);
    try arr.resolve(&cell, box, .{ .tolerance = 0.01 }, &boundary);
    try std.testing.expectEqual(66, arr.exits.items.len);
    try std.testing.expectEqual(1, boundary.edges.items.len);
    try std.testing.expectEqual(0, arr.exits.items[arr.changes.items[0]].side);
    try std.testing.expectEqual(2, arr.exits.items[arr.changes.items[1]].side);
}
