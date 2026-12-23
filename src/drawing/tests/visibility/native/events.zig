//! Properties of projected events and of the two consumers of a
//! single upper envelope. None depend on a subdivision schedule.
const std = @import("std");
const a = std.testing.allocator;
const expect = std.testing.expect;
const g = @import("../../../geometry.zig");
const Path = @import("../../../path/Path.zig");
const Measure = @import("../../../path/Measure.zig");
const Lift = @import("../../../path/Lift.zig");
const Ribbon = @import("../../../pen/Ribbon.zig");
const Visibility = @import("../../../Visibility.zig");
const Chart = @import("../../../visibility/native/Chart.zig");
const Cell = @import("../../../visibility/native/Cell.zig");
const Exit = @import("../../../visibility/native/Boundary.zig").Exit;
const B = @import("../../../algebra.zig").Bounds;
const winding = @import("../../../region/root.zig").windingAt;
const events = @import("../../../visibility/native/events.zig");

test "visibility oriented offsets distinguish the two roots on one section" {
    const pb = @import("../../../visibility/native/pullback.zig");
    const fiber = @import("../../../visibility/native/fiber.zig");
    var ctx = Chart.Context{ .ribbon = undefined, .lift = undefined, .remaining = 1000000, .max_depth = 30 };
    var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{} };
    defer cell.deinit();
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const box = g.BBox{ .min = .{ .x = 0, .y = -0.5 }, .max = .{ .x = 1, .y = 0.5 } };
    const exit = Exit{ .side = 3, .root = .{ .low = -0.5, .high = 0.5 }, .cut = 0 };
    const section = try pb.Rail.section(arena.allocator(), box, exit.side);
    // x=3s-1, y=x² has a horizontal tangent at the non-dyadic s=1/3.
    const c = g.Cubic{ .p0 = .{ .x = -1, .y = 1 }, .p1 = .{ .x = 0, .y = -1 }, .p2 = .{ .x = 1, .y = 0 }, .p3 = .{ .x = 2, .y = 4 } };
    for ([_]bool{ false, true }) |reverse| for ([_]f64{ -0.125, 0.125 }) |u| {
        const q = pb.Source{ .curve = if (reverse) c.reversed() else c, .chord = null, .limit = u, .window = if (reverse) .{ .low = 0.65, .high = 0.68 } else .{ .low = 0.32, .high = 0.35 } };
        const hit = try fiber.restrict(&cell, section, .{ .rail = q }, .{ .edge = .{ .exit = exit, .box = box } });
        try expect(hit != null and hit.?.root != null);
        var root = hit.?.root.?;
        try std.testing.expectEqual(.eq, try section.compare(&root, 1, if (reverse) -u else u));
    };
}

test "visibility parameter fibers separate windows and count one contact at any multiplicity" {
    const pb = @import("../../../visibility/native/pullback.zig");
    const fiber = @import("../../../visibility/native/fiber.zig");
    var ctx = Chart.Context{ .ribbon = undefined, .lift = undefined, .remaining = 1000000, .max_depth = 30 };
    var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{} };
    defer cell.deinit();
    const box = g.BBox{ .min = .{ .x = -0.1, .y = -0.1 }, .max = .{ .x = 0.1, .y = 0.1 } };
    const window = B{ .low = 0.46, .high = 0.54 };
    for ([_]f64{ 0, 1 }) |u| {
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const tmp = arena.allocator();
        // At t=1/2 both tangents are horizontal. The two cubic
        // graphs have third order contact in the zero-offset case.
        const source = pb.Source{ .chord = null, .limit = u, .window = window, .curve = .{
            .p0 = .{ .x = -3, .y = -1 - u },
            .p1 = .{ .x = -1, .y = 1 - u },
            .p2 = .{ .x = 1, .y = -1 - u },
            .p3 = .{ .x = 3, .y = 1 - u },
        } };
        var other = pb.Source{ .chord = null, .limit = -u, .window = window, .curve = .{
            .p0 = .{ .x = -3, .y = 1 + 3 * u },
            .p1 = .{ .x = -1, .y = -1 + u },
            .p2 = .{ .x = 1, .y = 1 - u },
            .p3 = .{ .x = 3, .y = -1 + 5 * u },
        } };
        const rail = try pb.Rail.from(tmp, source);
        const hit = (try fiber.restrict(&cell, rail, .{ .rail = other }, .{ .interior = box })).?;
        try expect(hit.root != null);
        var root = hit.root.?;
        try std.testing.expectEqual(.eq, try rail.compare(&root, 0, 0));
        other.window.low = 0.51;
        try expect((try fiber.restrict(&cell, rail, .{ .rail = other }, .{ .interior = box })).?.root == null);
    }
}

test "visibility orders sub-ulp events on either orientation independently of the drawing interval" {
    var ctx = Chart.Context{ .ribbon = undefined, .lift = undefined, .remaining = 100000, .max_depth = 30 };
    var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{} };
    defer cell.deinit();
    for ([_]f64{ 0x1p-45, 1, 0x1p45 }) |scale| {
        for ([_]u2{ 0, 1, 2, 3 }) |side| {
            const y = side % 2 != 0;
            const b = g.BBox{ .min = .{ .x = scale, .y = scale }, .max = .{ .x = scale * 3, .y = scale * 3 } };
            cell.projection = Chart.box(b);
            cell.cuts.clearRetainingCapacity();
            const origin = g.Point{ .x = if (y) 0 else 2 * scale, .y = if (y) 2 * scale else 0 };
            const slopes = [_]f64{ 0x1p-59, 0x1p-60, 0x1p-61 };
            var hits: [slopes.len]Exit = undefined;
            var planes: [slopes.len]Chart.Plane = undefined;
            for (slopes, &planes, 0..) |m, *p, i| {
                const n = g.Point{ .x = if (y) -m else 1, .y = if (y) 1 else -m };
                p.* = .{ .normal = n, .origin = origin, .scale = -1 };
                _ = try cell.add(.{ .section = p }, p.field(cell.projection));
                hits[i] = .{ .root = .{ .low = 2 * scale, .high = B.up(2 * scale) }, .side = side, .cut = i };
            }
            try expect(!try events.order(&cell, &hits, b));
            for (hits, 0..) |e, i| try expect(e.cut == if (side < 2) hits.len - 1 - i else i);
            try expect(try @import("../../../visibility/native/kernel.zig").implies(&cell, 2, 3));
            try expect(!try @import("../../../visibility/native/kernel.zig").implies(&cell, 3, 2));
        }
    }
}

test "visibility distinguishes exact incidence from touching enclosures" {
    var ctx = Chart.Context{ .ribbon = undefined, .lift = undefined, .remaining = 10000, .max_depth = 30 };
    var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{} };
    defer cell.deinit();
    const box = g.BBox{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 1, .y = 1 } };
    cell.projection = Chart.box(box);
    var hits: [2]Exit = undefined;
    var planes: [hits.len]Chart.Plane = undefined;
    for (&planes, 0..) |*p, i| {
        const k: f64 = @floatFromInt(i);
        p.* = .{ .origin = .{ .x = 0.5, .y = 0 }, .normal = .{ .x = 1, .y = k }, .scale = 1 };
        _ = try cell.add(.{ .section = p }, p.field(cell.projection));
        hits[i] = .{ .side = 0, .root = .point(0.5), .cut = i };
    }
    try expect(try events.order(&cell, &hits, box));
    try expect(!hits[0].grouped and hits[1].grouped and hits[1].simultaneous);
}

fn line(end: g.Point) !Path {
    var p = Path.init(a);
    errdefer p.deinit();
    try p.moveTo(end.scale(-1));
    try p.lineTo(end);
    return p;
}

test "visibility forward witnesses require strict unoccluded area before pruning a label" {
    var p = try line(.{ .x = 5, .y = 0 });
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, p, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 1, .cap = .butt }, .{ .width = 3, .cap = .butt } }, 0, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
    var branches = try Ribbon.Branches.init(a, &r, ctx.max_depth, 1024, &ctx.remaining);
    defer branches.deinit();
    const flags = try a.alloc(bool, 2);
    @memset(flags, false);
    var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{}, .stencil = .{ .seen = flags } };
    defer cell.deinit();
    try cell.stencil.?.discover(&cell, &branches);
    // Equal heights leave the decision to the ordered arrangement.
    try expect(!flags[0] and !flags[1]);
    var clips = try Visibility.certify(a, &r, &z, .{ .output = .stroke_clips }, .{});
    defer clips.deinit();
    try expect(clips.paths[0].segments.len == 0 and clips.paths[1].segments.len != 0);
}

test "visibility clipping agrees with visible ink for signed crossings, layer grants and zero gap" {
    const dirs = [_]g.Point{ .{ .x = 1, .y = 0 }, .{ .x = 0.6, .y = 0.8 } };
    var p = try line(dirs[0].scale(4));
    defer p.deinit();
    var q = try line(dirs[1].scale(4));
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{.{ .{ .path = 0, .contour = 0, .time = 0.5 }, .{ .path = 1, .contour = 0, .time = 0.5 } }});
    defer l.deinit();
    for ([_]bool{ true, false }) |first| {
        var z = try l.solve(&.{first}, .{});
        defer z.deinit();
        for ([_]f64{ 0, 0.375 }) |gap| {
            var r = try Ribbon.init(a, &l, &.{ .{ .width = 1, .cap = .butt }, .{ .width = 1, .cap = .butt } }, gap, .{});
            defer r.deinit();
            for ([_]Visibility.Policy{ .{}, .{ .mode = .layers, .grants = &.{} }, .{ .grants = &.{.{ .from = 0, .to = 1 }} } }) |policy| {
                var areas = try Visibility.certify(a, &r, &z, .{}, policy);
                defer areas.deinit();
                var masks = try Visibility.certify(a, &r, &z, .{ .output = .stroke_clips }, policy);
                defer masks.deinit();
                for (0..25) |i| for (0..25) |j| {
                    const pt = g.Point{ .x = (@as(f64, @floatFromInt(i)) - 11.5) / 8, .y = (@as(f64, @floatFromInt(j)) - 11.25) / 8 };
                    for (dirs, 0..) |d, k| {
                        const ink = @abs(d.cross(pt)) < 0.5;
                        const over = (k == 0) == first;
                        const other = @abs(dirs[1 - k].cross(pt));
                        const halo = policy.grants == null or (k == 1 and policy.grants.?.len != 0);
                        const expected = ink and (over or other >= (if (halo) 0.5 + gap else if (policy.mode == .front) @as(f64, 0.5) else 0));
                        try std.testing.expectEqual(expected, try winding(areas.paths[k], pt) != 0);
                        try std.testing.expectEqual(expected, ink and try winding(masks.paths[k], pt) != 0);
                    }
                };
            }
        }
    }
}

test "visibility physical clearance follows projected support lines under shear, reflection and scaling" {
    var p = try line(.{ .x = 16, .y = 0 });
    defer p.deinit();
    var q = try line(.{ .x = 0, .y = 16 });
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{.{ .{ .path = 0, .contour = 0, .time = 0.5 }, .{ .path = 1, .contour = 0, .time = 0.5 } }});
    defer l.deinit();
    var z = try l.solve(&.{false}, .{});
    defer z.deinit();
    for ([_]f64{ -1, 0, 0.5, 2 }) |s| {
        const nib = [_]g.Point{
            .{ .x = -2 - s, .y = -1 }, .{ .x = 2 - s, .y = -1 },
            .{ .x = 2 + s, .y = 1 },   .{ .x = -2 + s, .y = 1 },
        };
        const gap = 0.75;
        const reach = 2 + @abs(s) + gap;
        var r = try Ribbon.fromStrokes(a, &l, &.{ .{ .width = 1, .cap = .butt }, .{ .nib = .{ .polygon = &nib }, .cap = .butt } }, gap, .{});
        defer r.deinit();
        var masks = try Visibility.certify(a, &r, &z, .{ .output = .stroke_clips }, .{});
        defer masks.deinit();
        var areas = try Visibility.certify(a, &r, &z, .{}, .{});
        defer areas.deinit();
        for ([_]f64{ -1, 1 }) |side| {
            for ([_]f64{ -0.01, 0.01 }) |shift| {
                const pt = g.Point{ .x = side * (reach + shift), .y = 0.125 };
                try std.testing.expectEqual(shift > 0, try winding(masks.paths[0], pt) != 0);
                try std.testing.expectEqual(shift > 0, try winding(areas.paths[0], pt) != 0);
            }
        }
    }
}

test "visibility preserves the analytic intersections and chord error of two offset families" {
    const d: f64 = 6;
    var p = try Path.circle(a, .zero, 6);
    defer p.deinit();
    var q = try Path.circle(a, .{ .x = d, .y = 0 }, 6);
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 2 }, .{ .width = 2 } }, 0, .{});
    defer r.deinit();
    for ([_]f64{ 0.01, 0.0001 }) |tol| {
        var v = try Visibility.certify(a, &r, &z, .{ .tolerance = tol }, .{});
        defer v.deinit();
        const radii = [_]f64{ 5, 7 };
        const lower = v.paths[0];
        for (radii) |x| for (radii) |y| {
            const u = (x * x - y * y + d * d) / (2 * d);
            const h = @sqrt(x * x - u * u);
            for ([_]f64{ h, -h }) |w| {
                const target = g.Point{ .x = u, .y = w };
                var nearest = std.math.inf(f64);
                for (0..lower.segments.len) |i| switch (lower.segments.get(i)) {
                    .line, .move => |pt| nearest = @min(nearest, pt.distance(target)),
                    else => {},
                };
                try expect(nearest <= tol);
            }
        };
        const center = g.Point{ .x = d, .y = 0 };
        const top = v.paths[1];
        var start: g.Point = undefined;
        var prior: g.Point = undefined;
        for (0..top.segments.len) |i| {
            const pt = switch (top.segments.get(i)) {
                .move => |pt| {
                    start = pt;
                    prior = pt;
                    continue;
                },
                .line => |pt| pt,
                .close => start,
                else => return error.UnexpectedSegment,
            };
            const radius = if (prior.distance(center) < 6) radii[0] else radii[1];
            try expect(@max(pt.distance(center), prior.distance(center)) <= radius + tol);
            try expect(g.distanceToSegment(center, prior, pt) >= radius - tol);
            prior = pt;
        }
    }
}

test "visibility deterministic subtree merge retains every vertex and enforces the global limit" {
    const Budget = @import("../../../algebra.zig").Budget;
    var p = try Path.circle(a, .zero, 5);
    defer p.deinit();
    var q = try Path.circle(a, .{ .x = 4, .y = 1 }, 4);
    defer q.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{});
    defer l.deinit();
    var z = try l.solve(&.{}, .{});
    defer z.deinit();
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 1 }, .{ .width = 1 } }, 0.25, .{});
    defer r.deinit();
    for ([_]Visibility.Options{ .{}, .{ .output = .stroke_clips } }) |spec| {
        var serial = try Visibility.certify(a, &r, &z, spec, .{});
        defer serial.deinit();
        var budget = Budget{ .child = a, .remaining = std.math.maxInt(usize), .io = std.testing.io };
        const mem = budget.allocator();
        var opts = spec;
        for ([_]usize{ 2, 3, 4 }) |jobs| {
            opts.workers = .init(std.testing.io, jobs);
            var parallel = try Visibility.certify(mem, &r, &z, opts, .{});
            defer parallel.deinit();
            try std.testing.expectEqual(serial.stats.fragments, parallel.stats.fragments);
            for (serial.paths, parallel.paths) |x, y| {
                try std.testing.expectEqual(x.segments.len, y.segments.len);
                for (0..x.segments.len) |i| try std.testing.expectEqualDeep(x.segments.get(i), y.segments.get(i));
            }
        }
        opts.max_vertices = serial.stats.fragments - 1;
        try std.testing.expectError(error.GeometryWorkLimit, Visibility.certify(mem, &r, &z, opts, .{}));
        try std.testing.expectEqual(std.math.maxInt(usize), budget.remaining);
    }
}
