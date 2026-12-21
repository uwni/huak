//! Finite-width envelope and vector boundary extraction. Freeze the
//! measured contours and lift for construction and solve measurements.
const std = @import("std");
const d = @import("drawing");
const Visibility = d.Visibility;
const Ribbon = d.pen.Ribbon;
const Allocator = std.mem.Allocator;
const run = @import("support/measure.zig").runWith;

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    var p = d.Path.init(a);
    defer p.deinit();
    try p.moveTo(.{ .x = -8, .y = 0 });
    try p.lineTo(.{ .x = 8, .y = 0 });
    var q = try p.transformed(a, .rotation(std.math.pi / 2.0));
    defer q.deinit();
    try fixture(init, "lines", &.{ p, q }, 0.001, 1, 0.5, 128);
    const quarter = d.Path.Arc.quarter;
    var arc = try d.Path.arcs.arc(a, .{ .x = 2, .y = -63.0 / 8.0 }, 65.0 / 8.0, 1.5 * quarter, -quarter);
    defer arc.deinit();
    try fixture(init, "switch", &.{ p, arc }, 0.001, 2, 0, 1);
    var c = try d.Path.circle(a, .zero, 22);
    defer c.deinit();
    var b = try d.Path.circle(a, .{ .x = 22, .y = 0 }, 22);
    defer b.deinit();
    try fixture(init, "circles", &.{ c, b }, 0.01, 2.2, 0.65, 1);
    var u = try d.Path.fromCubics(a, &.{.{ .p0 = .zero, .p1 = .{ .x = -39, .y = -48 }, .p2 = .{ .x = -78, .y = -48 }, .p3 = .{ .x = 27, .y = 0 } }}, false);
    defer u.deinit();
    try fixture(init, "self", &.{u}, 0.01, 2.2, 0.65, 1);
    try fixture(init, "self-fine", &.{u}, 0.001, 2.2, 0.65, 1);
}

fn fixture(init: std.process.Init, comptime name: []const u8, paths: []const d.Path, tol: f64, width: f64, gap: f64, repeats: usize) !void {
    const a = init.gpa;
    const hits = try d.crossings.find(a, paths, .{});
    defer a.free(hits);
    const pairs = try a.alloc(d.Lift.Pair, hits.len);
    defer a.free(pairs);
    const order = try a.alloc(bool, hits.len);
    defer a.free(order);
    for (hits, pairs, order, 0..) |hit, *pair, *over, i| {
        pair.* = .{ hit.first, hit.second };
        over.* = i % 2 == 0;
    }
    const measures = try a.alloc(d.Measure, paths.len);
    defer a.free(measures);
    var n: usize = 0;
    defer for (measures[0..n]) |*m| m.deinit();
    for (paths, measures) |path, *m| {
        m.* = try d.Measure.init(a, path, .{ .tolerance = tol });
        n += 1;
    }
    var l = try d.Lift.Layout.init(a, measures, pairs);
    defer l.deinit();
    var z = try l.solve(order, .{});
    defer z.deinit();
    const pens = try a.alloc(d.DisplayList.Pen, paths.len);
    defer a.free(pens);
    @memset(pens, .{ .width = width, .cap = .round, .join = .round });
    var r = try Ribbon.init(a, &l, pens, gap, .{});
    defer r.deinit();
    const opts: Visibility.Options = .{ .tolerance = tol };
    var v = try Visibility.init(a, &r, &z, opts);
    defer v.deinit();
    std.debug.print("{s} facets={d} ", .{ name, v.facets.len });
    {
        var result = try v.solve(a, .{});
        defer result.deinit();
        var edges: usize = 0;
        for (result.paths) |path| edges += path.segments.len;
        const s = result.stats;
        std.debug.print("candidates={d} comparisons={d} cuts={d} fragments={d} commands={d}\n", .{ s.candidates, s.comparisons, s.cuts, s.fragments, edges });
    }
    try run(init, name ++ "-compile", repeats, compile, .{ &r, &z, opts });
    try run(init, name ++ "-solve", repeats, solve, .{&v});
    try run(init, name ++ "-branches", 128, decompose, .{ &r, opts });
    var stats: Visibility.Stats = undefined;
    try run(init, name ++ "-native", 1, native, .{ &r, &z, opts, &stats });
    std.debug.print("{s}-work cells={d} initial_charts={d} joint_steps={d} depth_exits={d} joint_exits={d} fragments={d} reused_exits={d} native_arcs={d} arc_splits={d} transported={d} joins={d} native_joins={d} peak_frontier={d} row_queries={d} seam_exits={d} section_exits={d} lateral_exits={d} fold_exits={d} joint_fold_exits={d} slab_splits={d}\n", .{
        name, stats.intervals, stats.initial_charts, stats.joint_steps, stats.depth_exits, stats.joint_exits, stats.fragments, stats.reused_exits, stats.native_arcs, stats.arc_splits, stats.transported, stats.joins, stats.native_joins, stats.peak_frontier, stats.row_queries, stats.seam_exits, stats.section_exits, stats.lateral_exits, stats.fold_exits, stats.joint_fold_exits, stats.slab_splits,
    });
}

noinline fn decompose(a: Allocator, _: usize, r: *const Ribbon, opts: Visibility.Options) !u64 {
    var work = opts.max_work;
    var branches = try Ribbon.Branches.init(a, r, opts.max_depth, opts.max_branches, &work);
    defer branches.deinit();
    return branches.items.items.len;
}

noinline fn compile(a: Allocator, _: usize, r: *const Ribbon, z: *const d.Lift, opts: Visibility.Options) !u64 {
    var v = try Visibility.init(a, r, z, opts);
    defer v.deinit();
    return v.facets.len;
}

noinline fn solve(a: Allocator, _: usize, v: *const Visibility) !u64 {
    var result = try v.solve(a, .{});
    defer result.deinit();
    return digest(result.paths);
}

noinline fn native(a: Allocator, _: usize, r: *const Ribbon, z: *const d.Lift, opts: Visibility.Options, stats: *Visibility.Stats) !u64 {
    var result = try Visibility.certify(a, r, z, opts, .{});
    defer result.deinit();
    stats.* = result.stats;
    return digest(result.paths);
}

fn digest(paths: []const d.Path) u64 {
    var hash: u64 = 0;
    for (paths) |p| hash +%= @bitCast(p.signedArea());
    return hash;
}
