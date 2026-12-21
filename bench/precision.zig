//! Root isolation and direction predicates through the public drawing API.
const std = @import("std");
const core = @import("drawing");
const Allocator = std.mem.Allocator;
const run = @import("support/measure.zig").run;

pub fn main(init: std.process.Init) !void {
    try run(init, "sturm", 12, sturm);
    try run(init, "hull", 512, hull);
    try run(init, "line-hull", 512, lineHull);
    try run(init, "cubic-at", 65536, cubicAt);
    try run(init, "loop", 2048, loop);
    try run(init, "lines", 4096, lines);
    try run(init, "polynomial", 4096, polynomial);
    try run(init, "contact", 256, contact);
    try run(init, "sextic", 24, sextic);
    try run(init, "pair", 256, cubicPair);
    try run(init, "nine", 32, cubicNine);
    try run(init, "arc-line", 256, arcLine);
    try run(init, "cluster", 8, cluster);
    try run(init, "pair-close", 4, closePair);
    try run(init, "joined", 128, joined);
}

noinline fn sturm(a: Allocator, i: usize) !u64 {
    const alg = core.algebra;
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    const s = pool.allocator();
    // Two irrational roots and one repeated rational root. Vary the
    // radicand, keeping all roots inside the search window.
    const k = 2 + @as(f64, @floatFromInt(i % 13)) / 16;
    var p: [5]alg.Rational = undefined;
    for (&p, [_]f64{ -k, 2 * k, 1 - k, -2, 1 }) |*c, v| c.* = try .from(s, v);
    var out: [4]alg.sturm.Root = undefined;
    var work: usize = 200000;
    const roots = try alg.sturm.isolate(s, a, &p, -2, 2, &work, .multiplicities, &out);
    if (roots.len != 3 or roots[1].multiplicity != 2 or roots[1].low != 1 or
        roots[0].high != -roots[2].low or roots[2].multiplicity != 1) return error.BadRoots;
    return @bitCast(roots[2].high);
}

fn makeHull(a: Allocator, i: usize, comptime flat: bool) !u64 {
    var path = core.Path.init(a);
    defer path.deinit();
    for (0..64) |j| {
        const x: f64 = @floatFromInt((j * 13 + i) % 64);
        const p: core.geometry.Point = .{ .x = x, .y = if (flat) x else x * x };
        if (j == 0) try path.moveTo(p) else try path.lineTo(p);
    }
    try path.close();
    var shape = try core.pen.makePen(a, path);
    defer shape.deinit();
    try shape.nib.validate();
    if (shape.nib.polygon.len != (if (flat) @as(usize, 2) else 64)) return error.BadHull;
    return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(shape.nib.polygon));
}

noinline fn hull(a: Allocator, i: usize) !u64 {
    return makeHull(a, i, false);
}

noinline fn lineHull(a: Allocator, i: usize) !u64 {
    return makeHull(a, i, true);
}

const Point = core.geometry.Point;
const Cubic = core.geometry.Cubic;
const intersect = core.Path.cubic_intersect;

fn checkHits(a: Allocator, hits: []intersect.Intersection, expected: usize) !u64 {
    defer a.free(hits);
    if (hits.len != expected) return error.BadRoots;
    var hash: u64 = hits.len;
    for (hits) |hit| {
        if (!hit.point.isFinite() or !(hit.a >= 0 and hit.a <= 1 and hit.b >= 0 and hit.b <= 4)) return error.BadRoots;
        hash = hash *% 31 +% @as(u64, @intFromFloat(@round(hit.a * 1e6))) +% @as(u64, @intFromFloat(@round(hit.b * 1e6)));
    }
    return hash;
}

noinline fn lines(a: Allocator, i: usize) !u64 {
    const k: f64 = @floatFromInt(1 + i % 17);
    return checkHits(a, try intersect.intersectLineCubic(a, .zero, .{ .x = k, .y = 2 }, Cubic.line(.{ .x = 0, .y = 1 }, .{ .x = k, .y = 0 })), 1);
}

noinline fn polynomial(a: Allocator, i: usize) !u64 {
    const k = @as(f64, @floatFromInt(1 + i % 17)) / 32;
    const c = Cubic{ .p0 = .{ .x = 0, .y = -1 }, .p1 = .{ .x = 1, .y = -2 }, .p2 = .{ .x = 2, .y = 0.5 }, .p3 = .{ .x = 3, .y = 1 } };
    return checkHits(a, try intersect.intersectLineCubic(a, .{ .x = -1, .y = k }, .{ .x = 4, .y = k }, c), 1);
}

noinline fn contact(a: Allocator, i: usize) !u64 {
    const k: f64 = @floatFromInt(1 + i % 17);
    const c = Cubic{ .p0 = .{ .x = 0, .y = 3 * k }, .p1 = .{ .x = 1, .y = -k }, .p2 = .{ .x = 2, .y = -k }, .p3 = .{ .x = 3, .y = 3 * k } };
    return checkHits(a, try intersect.intersectLineCubic(a, .zero, .{ .x = 3, .y = 0 }, c), 1);
}

noinline fn sextic(a: Allocator, i: usize) !u64 {
    var circle = try core.Path.circle(a, .zero, 1);
    defer circle.deinit();
    var p = core.Path.init(a);
    defer p.deinit();
    const y = @as(f64, @floatFromInt(i % 17)) / 512;
    try p.moveTo(.{ .x = -2, .y = 0.125 + y });
    try p.cubicTo(.{ .x = 10, .y = 0.375 + y }, .{ .x = -10, .y = 0.625 + y }, .{ .x = 2, .y = 0.875 + y });
    return checkHits(a, try core.Path.intersect.intersectionDetails(p, a, circle, 1e-11), 6);
}

noinline fn cubicAt(_: Allocator, i: usize) !u64 {
    const c = Cubic{ .p0 = .{ .x = -1, .y = 1 }, .p1 = .{ .x = 0, .y = -1 }, .p2 = .{ .x = 1, .y = 0 }, .p3 = .{ .x = 2, .y = 4 } };
    const p = c.at(@as(f64, @floatFromInt(i % 127)) / 128);
    return @bitCast(p.x + p.y);
}

noinline fn loop(a: Allocator, i: usize) !u64 {
    const y: f64 = @floatFromInt(1 + i % 19);
    const c = Cubic{ .p0 = .zero, .p1 = .{ .x = -13, .y = -y }, .p2 = .{ .x = -26, .y = -y }, .p3 = .{ .x = 9, .y = 0 } };
    var path = try core.Path.fromCubics(a, &.{c}, false);
    defer path.deinit();
    const hits = try core.crossings.find(a, &.{path}, .{});
    defer a.free(hits);
    if (hits.len != 1 or @abs(hits[0].first.time - 0.25) > 1e-13 or @abs(hits[0].second.time - 0.75) > 1e-13) return error.BadRoots;
    return @intFromFloat(@round(-hits[0].point.y * 1e6));
}

// Two events in one binary64 parameter cell. This exercises the bounded
// rational workspace, independently of ordinary filtered calls.
noinline fn cluster(a: Allocator, i: usize) !u64 {
    const r = std.math.ldexp(@as(f64, 1), -60 - @as(i32, @intCast(i % 5)));
    const c = Cubic{ .p0 = .{ .x = -1, .y = 1 }, .p1 = .{ .x = 0, .y = -1 }, .p2 = .{ .x = 1, .y = 0 }, .p3 = .{ .x = 2, .y = 4 } };
    const hits = try intersect.intersectLineCubic(a, .{ .x = -2 * r, .y = r * r }, .{ .x = 2 * r, .y = r * r }, c);
    defer a.free(hits);
    if (hits.len != 2 or hits[0].a != 0.25 or hits[1].a != 0.75 or hits[0].b != hits[1].b) return error.BadRoots;
    return @bitCast(hits[1].point.x);
}

noinline fn cubicPair(a: Allocator, i: usize) !u64 {
    const y = @as(f64, @floatFromInt(i % 11)) / 512;
    const c = Cubic{ .p0 = .zero, .p1 = .{ .x = 2, .y = 3 }, .p2 = .{ .x = 3, .y = 3 }, .p3 = .{ .x = 5, .y = 5 } };
    const d = Cubic{ .p0 = .{ .x = 0, .y = 5 + y }, .p1 = .{ .x = 1, .y = 3 }, .p2 = .{ .x = 3, .y = 1 }, .p3 = .{ .x = 4, .y = 0 } };
    return checkHits(a, try intersect.intersectCubics(a, c, d, 1e-9), 1);
}

noinline fn cubicNine(a: Allocator, i: usize) !u64 {
    const h = 6 + @as(f64, @floatFromInt(i % 11)) / 16;
    const c = Cubic{ .p0 = .{ .x = -3, .y = -h }, .p1 = .{ .x = -1, .y = 5 * h }, .p2 = .{ .x = 1, .y = -5 * h }, .p3 = .{ .x = 3, .y = h } };
    const d = Cubic{ .p0 = .{ .x = -h, .y = -3 }, .p1 = .{ .x = 5 * h, .y = -1 }, .p2 = .{ .x = -5 * h, .y = 1 }, .p3 = .{ .x = h, .y = 3 } };
    return checkHits(a, try intersect.intersectCubics(a, c, d, 1e-8), 9);
}

noinline fn arcLine(a: Allocator, i: usize) !u64 {
    var path = try core.Path.arcs.arc(a, .zero, 1, 0, core.Path.Arc.quarter);
    defer path.deinit();
    var line = core.Path.init(a);
    defer line.deinit();
    const h = 0.25 + @as(f64, @floatFromInt(i % 11)) / 32;
    try line.moveTo(.{ .x = 0, .y = h });
    try line.lineTo(.{ .x = 2, .y = h });
    return checkHits(a, try core.Path.intersect.intersectionDetails(path, a, line, 1e-12), 1);
}

// Correctness-sensitive inputs which the previous subdivision did not
// always resolve. Keep them after the common suite for RSS comparisons.
noinline fn closePair(a: Allocator, i: usize) !u64 {
    const e = std.math.ldexp(@as(f64, 1), -58 - @as(i32, @intCast(i % 5)));
    const left = Cubic{ .p0 = .{ .x = -1, .y = 1 }, .p1 = .zero, .p2 = .{ .x = 1, .y = -4 }, .p3 = .{ .x = 2, .y = 16 } };
    const right = Cubic{ .p0 = .{ .x = -1, .y = e }, .p1 = .{ .x = 0, .y = e }, .p2 = .{ .x = 2, .y = e }, .p3 = .{ .x = 6, .y = 2 * e } };
    return checkHits(a, try intersect.intersectCubics(a, left, right, 1e-6), 2);
}

noinline fn joined(a: Allocator, i: usize) !u64 {
    const h: f64 = @floatFromInt(16 + i % 5);
    const loop_curve = Cubic{ .p0 = .zero, .p1 = .{ .x = -13, .y = -h }, .p2 = .{ .x = -26, .y = -h }, .p3 = .{ .x = 9, .y = 0 } };
    const split = loop_curve.split(0.375);
    return checkHits(a, try intersect.intersectCubics(a, split.left, split.right, 1e-9), 2);
}
