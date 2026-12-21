//! Freeze native curves and measured lengths outside the timing loop.
//! Each sample batch reads the same offsets, with and without frame reuse.
const std = @import("std");
const core = @import("drawing");
const Lift = core.Lift;
const Ribbon = core.pen.Ribbon;
const Pen = core.DisplayList.Pen;
const Allocator = std.mem.Allocator;
const run = @import("support/measure.zig").runWith;

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    var p = core.Path.init(a);
    defer p.deinit();
    try p.moveTo(.zero);
    for (0..64) |i| {
        const x: f64 = @floatFromInt(i * 6);
        const sign: f64 = if (i % 2 == 0) 1 else -1;
        try p.cubicTo(.{ .x = x + 2, .y = 3 * sign }, .{ .x = x + 4, .y = 3 * sign }, .{ .x = x + 6, .y = 0 });
    }
    var arc = try core.Path.circle(a, .zero, 2);
    defer arc.deinit();
    try arc.transform(.{ .a = 1.75, .c = 0.125 });
    try fixture(init, "coarse", p, 0.05, .{ .width = 2 }, false);
    try fixture(init, "fine", p, 0.0005, .{ .width = 2 }, true);
    try fixture(init, "dash", p, 0.0005, .{ .width = 2, .dash = &.{ 5, 8 }, .cap = .round }, false);
    try fixture(init, "affine", arc, 0.0005, .{ .width = 2 }, true);
}

fn branch(time: f64) Lift.Branch {
    return .{ .path = 0, .contour = 0, .time = time };
}

fn fixture(init: std.process.Init, comptime name: []const u8, path: core.Path, tolerance: f64, pen: Pen, comptime query: bool) !void {
    var m = try core.Measure.init(init.gpa, path, .{ .tolerance = tolerance });
    defer m.deinit();
    const len: f64 = @floatFromInt(m.curveCount());
    var layout = try Lift.Layout.init(init.gpa, &.{m}, &.{.{ branch(len / 4), branch(3 * len / 4) }});
    defer layout.deinit();
    var lift = try layout.solve(&.{true}, .{});
    defer lift.deinit();
    var r = try Ribbon.init(init.gpa, &layout, &.{pen}, 0.35, .{});
    defer r.deinit();
    const bytes = r.patches.len * @sizeOf(Ribbon.Patch) + r.fans.len * @sizeOf(Ribbon.Fan) + @sizeOf(Ribbon.Width);
    std.debug.print("{s} native={d} measured={d} patches={d} fans={d} retained_bytes={d}\n", .{ name, m.curveCount(), m.edges.len, r.patches.len, r.fans.len, bytes });
    try run(init, name ++ "-build", 64, build, .{ &layout, pen });
    if (query) {
        const count: usize = 16384 / r.patches.len;
        for (0..8) |i| {
            const baseline = try Samples(false).measure(init.gpa, i, &r, &lift);
            if (baseline != try Samples(true).measure(init.gpa, i, &r, &lift)) return error.SampleMismatch;
        }
        try run(init, name ++ "-independent", count, Samples(false).measure, .{ &r, &lift });
        try run(init, name ++ "-sections", count, Samples(true).measure, .{ &r, &lift });
        try run(init, name ++ "-bounds", count, boxes, .{ &r, &lift });
    }
}

noinline fn build(a: Allocator, i: usize, layout: *const Lift.Layout, pen: Pen) !u64 {
    var r = try Ribbon.init(a, layout, &.{pen}, 0.35, .{});
    defer r.deinit();
    return @as(u64, @bitCast(r.patches[i % r.patches.len].t.low)) +% r.patches.len;
}

fn Samples(comptime reuse: bool) type {
    return struct {
        noinline fn measure(_: Allocator, i: usize, r: *const Ribbon, z: *const Lift) !u64 {
            var hash: u64 = 0;
            for (r.patches, 0..) |p, k| {
                const fraction = @as(f64, @floatFromInt((i * 17 + k) % 128)) / 128;
                const t = std.math.lerp(p.t.low, p.t.high, fraction);
                const section = if (reuse) try r.section(z, k, t) else {};
                for ([_]f64{ -1.25, -1, 0, 1, 1.25 }) |u| {
                    const s = if (reuse) try section.at(u) else try r.sample(z, k, t, u);
                    hash +%= @bitCast(s.point.x + s.point.y + s.depth + s.jacobian);
                }
            }
            return hash;
        }
    };
}

noinline fn boxes(_: Allocator, i: usize, r: *const Ribbon, z: *const Lift) !u64 {
    var hash: u64 = 0;
    for (0..r.patches.len) |k| {
        var part = (try r.tile(k, .positive_halo)).?;
        part.t.low = @as(f64, @floatFromInt((i + k) % 8)) / 8;
        part.t.high = part.t.low + 0.125;
        const box = try r.bounds(z, part);
        hash +%= @bitCast(box.xy.min.x + box.xy.max.y + box.depth.low + box.depth.high);
    }
    return hash;
}
