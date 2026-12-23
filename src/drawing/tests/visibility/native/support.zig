//! Analytic section laws, independent of the adaptive subdivision.
const std = @import("std");
const expect = std.testing.expect;
const a = std.testing.allocator;
const g = @import("../../../geometry.zig");
const Path = @import("../../../path/Path.zig");
const Measure = @import("../../../path/Measure.zig");
const Lift = @import("../../../path/Lift.zig");
const Ribbon = @import("../../../pen/Ribbon.zig");
const Visibility = @import("../../../Visibility.zig");
const Chart = @import("../../../visibility/native/Chart.zig");
const Cell = @import("../../../visibility/native/Cell.zig");
const Arrangement = @import("../../../visibility/native/Arrangement.zig");
const Boundary = @import("../../../visibility/native/Boundary.zig");

fn branch(path: u32, time: f64) Lift.Branch {
    return .{ .path = path, .contour = 0, .time = time };
}

fn axis(end: g.Point) !Path {
    var p = Path.init(a);
    errdefer p.deinit();
    try p.moveTo(end.scale(-1));
    try p.lineTo(.zero);
    try p.lineTo(end);
    return p;
}

fn onlyDepth(cell: *const Cell) !usize {
    var id: ?usize = null;
    for (cell.cuts.items, 0..) |cut, i| {
        if (cut.support != .depth) continue;
        try expect(id == null);
        id = i;
    }
    return id orelse error.MissingComparison;
}

test "visibility independent and coincident sections preserve one continuous equality under permutation" {
    try sectionEquality(.{ .x = 4, .y = 0 });
    try sectionEquality(.{ .x = 3, .y = 4 });
}

fn sectionEquality(u: g.Point) !void {
    var p = try axis(u);
    defer p.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    const box = g.BBox{ .min = .{ .x = -0.25, .y = -0.125 }, .max = .{ .x = 0.25, .y = 0.125 } };
    for ([_]bool{ false, true }) |parallel| {
        const v = if (parallel) u.scale(-1) else g.Point{ .x = -u.y, .y = u.x };
        var q = try axis(v);
        defer q.deinit();
        var n = try Measure.init(a, q, .{});
        defer n.deinit();
        var l = try Lift.Layout.init(a, &.{ m, n }, &.{
            .{ branch(0, 0.5), branch(1, 0.5) }, .{ branch(0, 1.5), branch(1, 1.5) },
        });
        defer l.deinit();
        // Equal lengths give a depth difference p dot (u-v) / |u|².
        const normal = u.sub(v);
        const z = Lift{ .layout = &l, .levels = &.{ -0.5, -0.5, 0.5, 0.5 }, .stats = .{} };
        var r = try Ribbon.init(a, &l, &.{ .{ .width = 2, .cap = .butt }, .{ .width = 2, .cap = .butt } }, 0, .{});
        defer r.deinit();
        var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 1000000, .max_depth = 30 };
        var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
        defer cell.deinit();
        for (0..4 * 3 * 2) |rank| {
            var ids = [_]u32{ 0, 1, 2, 3 };
            var code = rank;
            for (&ids, 0..) |*id, i| {
                const left = ids.len - i;
                std.mem.swap(u32, id, &ids[i + code % left]);
                code /= left;
            }
            var seeds: [4]Chart = undefined;
            for (&seeds, ids) |*s, i| s.* = .{ .patch = i, .t = r.patches[i].t };
            try cell.build(box, &seeds);
            const id = try onlyDepth(&cell);
            const cut = &cell.cuts.items[id];
            const pair = cut.support.depth;
            try expect(pair.interior[0] and pair.interior[1]);
            var pieces = @import("../../../visibility/native/Cut.zig").pieces(cut.support, &cell, cell.projection);
            var count: usize = 0;
            while (try pieces.next()) |_| count += 1;
            try expect(count == (if (parallel) @as(usize, 2) else 4));
            const f = try cell.fieldAt(id, cell.projection, .differential);
            try expect(!f.gradient.x.contains(0));
            const positive = cell.terms.items[pair.over].source.path == 0;
            try expect((f.gradient.x.low > 0) == (positive == (normal.x > 0)));
            var arr: Arrangement = .{};
            defer arr.deinit(a);
            var out: Boundary = .{};
            defer out.deinit(a);
            try arr.resolve(&cell, box, .{ .tolerance = 0.001 }, &out);
            try expect(arr.exits.items.len == 2);
            for (arr.exits.items) |e| {
                try expect(e.cut == id and (e.side == 0 or e.side == 2));
                const y = Boundary.Exit.fixedCoordinate(box, e.side);
                try expect(e.root.contains(-y * normal.y / normal.x));
                if (parallel) try expect(e.witness == null);
            }
        }
    }
}

fn covered(cell: *Cell, p: g.Point, path: u32) !bool {
    for (cell.cuts.items, 0..) |*cut, i| {
        const b = (try cell.fieldAt(i, .point(p), .differential)).value;
        if (b.contains(0)) return error.IndeterminateSign;
        cut.positive = if (b.low > 0) std.math.maxInt(u64) else 0;
    }
    try cell.label();
    return cell.coverage(path) != 0;
}

test "visibility a product of independently subdivided domains preserves the affine order" {
    for ([_]usize{ 3, 5, 7 }) |n| {
        const length: f64 = @floatFromInt(n);
        var p = Path.init(a);
        defer p.deinit();
        try p.moveTo(.{ .x = -length, .y = 0 });
        for (1..n + 1) |i| try p.lineTo(.{ .x = @as(f64, @floatFromInt(2 * i)) - length, .y = 0 });
        var q = try p.transformed(a, .rotation(std.math.pi / 2.0));
        defer q.deinit();
        var m = try Measure.init(a, p, .{});
        defer m.deinit();
        var k = try Measure.init(a, q, .{});
        defer k.deinit();
        var l = try Lift.Layout.init(a, &.{ m, k }, &.{
            .{ branch(0, 0.5), branch(1, 0.5) }, .{ branch(0, length - 0.5), branch(1, length - 0.5) },
        });
        defer l.deinit();
        const z = Lift{ .layout = &l, .levels = &.{ -0.5, -0.5, 0.5, 0.5 }, .stats = .{} };
        var r = try Ribbon.init(a, &l, &.{ .{ .width = 2 * length, .cap = .butt }, .{ .width = 2 * length, .cap = .butt } }, 0, .{});
        defer r.deinit();
        var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 1000000, .max_depth = 30 };
        var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
        defer cell.deinit();
        const seeds = try a.alloc(Chart, r.patches.len);
        defer a.free(seeds);
        for (seeds, r.patches, 0..) |*s, patch, i| s.* = .{ .patch = @intCast(i), .t = patch.t };
        const extent = g.Point{ .x = length - 0.5, .y = length - 0.5 };
        const box = g.BBox{ .min = extent.scale(-1), .max = extent };
        for (0..seeds.len) |_| {
            std.mem.rotate(Chart, seeds, 1);
            try cell.build(box, seeds);
            const id = try onlyDepth(&cell);
            var pieces = @import("../../../visibility/native/Cut.zig").pieces(cell.cuts.items[id].support, &cell, cell.projection);
            var count: usize = 0;
            while (try pieces.next()) |_| count += 1;
            try expect(count == n * n);
            const f = try cell.fieldAt(id, cell.projection, .differential);
            try expect(!f.gradient.x.contains(0) and !f.gradient.y.contains(0));
            // The two heights have the same positive slope in x and y.
            for (0..n) |i| {
                const x = @as(f64, @floatFromInt(2 * i + 1)) - length;
                const point = g.Point{ .x = x, .y = -x + 0.25 };
                try expect(try covered(&cell, point, 0) == (point.x > point.y));
                try expect(try covered(&cell, point, 1) == (point.y > point.x));
            }
        }
    }
}

test "visibility clearance across a radial section respects both signed bands and individual grants" {
    var p = Path.init(a);
    defer p.deinit();
    try p.moveTo(.{ .x = -4, .y = 0 });
    try p.lineTo(.zero);
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    for ([_]f64{ 1, -1 }) |sign| {
        const y = sign * 0.75;
        var q = Path.init(a);
        defer q.deinit();
        try q.moveTo(.{ .x = -4, .y = y });
        try q.lineTo(.{ .x = 4, .y = y });
        var n = try Measure.init(a, q, .{});
        defer n.deinit();
        var l = try Lift.Layout.init(a, &.{ m, n }, &.{.{ branch(0, 0.5), branch(1, 0.5) }});
        defer l.deinit();
        const z = Lift{ .layout = &l, .levels = &.{ 0.75, 0 }, .stats = .{} };
        var r = try Ribbon.init(a, &l, &.{ .{ .width = 1, .cap = .round }, .{ .width = 1, .cap = .butt } }, 0.5, .{});
        defer r.deinit();
        const box = g.BBox{ .min = .{ .x = -0.03125, .y = y - 0.125 }, .max = .{ .x = 0.03125, .y = y + 0.125 } };
        var seeds: [4]Chart = undefined;
        var body: usize = undefined;
        var cap: usize = undefined;
        for (&seeds, r.patches, 0..) |*s, patch, i| {
            s.* = .{ .patch = @intCast(i), .t = patch.t };
            if (patch.path != 0) continue;
            if (patch.kind == .body) body = @intCast(i);
            if (patch.kind == .cap and r.fans[patch.index].time == 1) cap = @intCast(i);
        }
        var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
        for ([_]?usize{ null, body, cap }) |allowed| {
            const grants = [_]Visibility.Grant{.{ .from = 0, .to = 1, .from_patch = allowed }};
            var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{ .grants = &grants, .mode = .layers } };
            defer cell.deinit();
            try cell.build(box, &seeds);
            const id = try onlyDepth(&cell);
            try expect(cell.cuts.items[id].divided(&cell) == (allowed == null));
            for ([_]f64{ -0.02, 0.02 }) |x| {
                const enabled = allowed == null or allowed == (if (x < 0) body else cap);
                try expect(try covered(&cell, .{ .x = x, .y = sign * 0.6875 }, 1) == !enabled);
                try expect(try covered(&cell, .{ .x = x, .y = sign * 0.8125 }, 1));
            }
            if (allowed == null) {
                var arr: Arrangement = .{};
                defer arr.deinit(a);
                var out: Boundary = .{};
                defer out.deinit(a);
                try arr.resolve(&cell, box, .{ .tolerance = 0.01 }, &out);
                try expect(arr.exits.items.len == 2);
                for (arr.exits.items) |e| {
                    const x = Boundary.Exit.fixedCoordinate(box, e.side);
                    const root = if (x < 0) y else sign * @sqrt(y * y - x * x);
                    try expect(e.cut == id and e.root.contains(root));
                }
            }
        }
    }
}

test "visibility only a closed contour identifies its first and last visits to the same section" {
    var q = Path.init(a);
    defer q.deinit();
    try q.moveTo(.{ .x = 0, .y = -4 });
    try q.lineTo(.{ .x = 0, .y = 4 });
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    for ([_]bool{ false, true }) |closed| {
        var p = Path.init(a);
        defer p.deinit();
        try p.moveTo(.zero);
        try p.lineTo(.{ .x = 4, .y = 0 });
        try p.lineTo(.{ .x = 4, .y = 4 });
        try p.lineTo(.{ .x = -4, .y = 4 });
        try p.lineTo(.{ .x = -4, .y = 0 });
        try p.lineTo(.zero);
        if (closed) try p.close();
        var m = try Measure.init(a, p, .{});
        defer m.deinit();
        var l = try Lift.Layout.init(a, &.{ m, n }, &.{
            .{ branch(0, 0.5), branch(1, 0.25) }, .{ branch(0, 4.5), branch(1, 0.75) },
        });
        defer l.deinit();
        var r = try Ribbon.init(a, &l, &.{ .{ .width = 2, .cap = .butt }, .{ .width = 2, .cap = .butt } }, 0, .{});
        defer r.deinit();
        var seeds: [3]Chart = undefined;
        var count: usize = 0;
        for (r.patches, 0..) |patch, i| {
            if (patch.kind != .body or (patch.index != 0 and patch.index != 4)) continue;
            seeds[count] = .{ .patch = @intCast(i), .t = patch.t };
            count += 1;
        }
        try expect(count == seeds.len);
        const box = g.BBox{ .min = .{ .x = -0.25, .y = -0.125 }, .max = .{ .x = 0.25, .y = 0.125 } };
        // Vary the separation down to roundoff. Neither closeness
        // nor equal sampled heights can identify distinct visits.
        for ([_]f64{ 0.0, std.math.floatEps(f64), 0.01 }) |delta| {
            const z = Lift{ .layout = &l, .levels = &.{ -delta, -0.5, delta, 0.5 }, .stats = .{} };
            var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
            var cell = Cell{ .ctx = &ctx, .a = a, .policy = .{} };
            defer cell.deinit();
            try cell.build(box, &seeds);
            var comparisons: usize = 0;
            for (cell.cuts.items) |cut| {
                if (cut.support != .depth) continue;
                comparisons += 1;
                try expect(cut.divided(&cell) == closed);
            }
            try expect(comparisons == (if (closed) @as(usize, 1) else 2));
            if (closed and delta == 0) {
                var arr: Arrangement = .{};
                defer arr.deinit(a);
                var out: Boundary = .{};
                defer out.deinit(a);
                try arr.resolve(&cell, box, .{ .tolerance = 0.001 }, &out);
                try expect(arr.exits.items.len == 2);
                for (arr.exits.items) |e| try expect(e.root.contains(0));
            }
            ctx.remaining = 0;
            try std.testing.expectError(error.GeometryWorkLimit, cell.build(box, &seeds));
        }
    }
}

test "visibility a product of two continued fields grants no permission to missing pairs" {
    var p = try axis(.{ .x = 4, .y = 0 });
    defer p.deinit();
    var q = Path.init(a);
    defer q.deinit();
    try q.moveTo(.{ .x = 0, .y = -3.25 });
    try q.lineTo(.{ .x = 0, .y = 0.75 });
    try q.lineTo(.{ .x = 0, .y = 4.75 });
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n }, &.{.{ branch(0, 1), branch(1, 1) }});
    defer l.deinit();
    const z = Lift{ .layout = &l, .levels = &.{ 0.8125, 0 }, .stats = .{} };
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 1, .cap = .butt }, .{ .width = 1, .cap = .butt } }, 0.5, .{});
    defer r.deinit();
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = 100000, .max_depth = 30 };
    var seeds: [4]Chart = undefined;
    for (&seeds, r.patches, 0..) |*s, patch, i| s.* = .{ .patch = @intCast(i), .t = patch.t };
    for ([_]bool{ false, true }) |swap| {
        const grants = [_]Visibility.Grant{
            .{ .from = 0, .to = 1, .from_patch = 0, .to_patch = if (swap) 3 else 2 },
            .{ .from = 0, .to = 1, .from_patch = 1, .to_patch = if (swap) 2 else 3 },
        };
        var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{ .grants = &grants, .mode = .layers } };
        defer cell.deinit();
        try cell.build(.{ .min = .{ .x = -0.125, .y = 0.625 }, .max = .{ .x = 0.125, .y = 0.875 } }, &seeds);
        const pair = cell.cuts.items[try onlyDepth(&cell)].support.depth;
        try expect(pair.interior[0] and pair.interior[1]);
        try expect(cell.rules.items.len == 2);
        for ([_]f64{ -0.0625, 0.0625 }) |x| {
            for ([_]f64{ 0.6875, 0.78125, 0.84375 }) |y| {
                const granted = ((x < 0) == (y < 0.75)) != swap;
                try expect(try covered(&cell, .{ .x = x, .y = y }, 1) == (!granted or y > z.levels[0]));
            }
        }
        std.mem.reverse(Chart, &seeds);
    }
}

test "visibility three continued heights meet once regardless of the order of local winners" {
    var p = try axis(.{ .x = 4, .y = 0 });
    defer p.deinit();
    var q = try axis(.{ .x = 0, .y = 4 });
    defer q.deinit();
    var w = try axis(.{ .x = -4, .y = -4 });
    defer w.deinit();
    var m = try Measure.init(a, p, .{});
    defer m.deinit();
    var n = try Measure.init(a, q, .{});
    defer n.deinit();
    var o = try Measure.init(a, w, .{});
    defer o.deinit();
    var l = try Lift.Layout.init(a, &.{ m, n, o }, &.{
        .{ branch(0, 0.5), branch(1, 0.5) }, .{ branch(1, 1.5), branch(2, 0.5) }, .{ branch(2, 1.5), branch(0, 1.5) },
    });
    defer l.deinit();
    // x/4, y/4 and -(x+y)/4. A cycle of three strict inequalities
    // could make the apparent winner depend on an internal section.
    const z = Lift{ .layout = &l, .levels = &.{ -0.5, -0.5, 0.5, -1, 1, 0.5 }, .stats = .{} };
    var r = try Ribbon.init(a, &l, &.{ .{ .width = 2, .cap = .butt }, .{ .width = 2, .cap = .butt }, .{ .width = 2, .cap = .butt } }, 0, .{});
    defer r.deinit();
    const opts = Visibility.Options{ .tolerance = 0.01 };
    const extent = g.Point{ .x = 0x1p-9, .y = 0x1p-11 };
    const box = g.BBox{ .min = extent.scale(-1), .max = extent };
    var seeds: [6]Chart = undefined;
    for (&seeds, r.patches, 0..) |*s, patch, i| s.* = .{ .patch = @intCast(i), .t = patch.t };
    var ctx = Chart.Context{ .ribbon = &r, .lift = &z, .remaining = opts.max_work, .max_depth = opts.max_depth };
    var cell = Cell{ .a = a, .ctx = &ctx, .policy = .{} };
    defer cell.deinit();
    for (0..seeds.len) |_| {
        try cell.build(box, &seeds);
        var arr: Arrangement = .{};
        defer arr.deinit(a);
        var out: Boundary = .{};
        defer out.deinit(a);
        try arr.resolve(&cell, box, opts, &out);
        try expect(arr.exits.items.len == 6);
        try expect(out.interior.items.len == 1 and out.interior.items[0].eql(.zero));
        for (arr.exits.items) |e| {
            try expect(e.side == 0 or e.side == 2);
            const y = Boundary.Exit.fixedCoordinate(box, e.side);
            try expect(e.root.contains(y) or e.root.contains(-2 * y) or e.root.contains(-0.5 * y));
        }
        std.mem.rotate(Chart, &seeds, 1);
    }
}
