const std = @import("std");
const algebra = @import("../../algebra.zig");
const Q = algebra.Rational;
const Root = algebra.sturm.Root;
const isolate = algebra.sturm.isolate;

test "local root order resolves shared irrational factors and distinct roots in one floating cell" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var work: usize = 100000;
    const q = try Q.from(a, -0.5);
    const one = try Q.fromInt(a, 1);
    const zero = try Q.fromInt(a, 0);
    const near = try q.sub(try Q.from(a, 0x1p-90));
    const p = [_][]const Q{ &.{ q, zero, one }, &.{ zero, q, zero, one }, &.{ near, zero, one } };
    var values: [3]algebra.RootValue = undefined;
    for (p, &values) |poly, *v| {
        var out: [3]Root = undefined;
        const local = try algebra.sturm.Isolation.window(a, t.allocator, poly, &work, 0.5, 1, &out);
        try t.expectEqual(1, local.roots.len);
        v.* = try algebra.RootValue.init(local.isolation, local.roots[0]);
    }
    try t.expectEqual(values[0].root.low, values[2].root.low);
    try t.expectEqual(values[0].root.high, values[2].root.high);
    try t.expectEqual(.eq, try values[1].order(&values[0]));
    try t.expectEqual(.lt, try values[0].order(&values[2]));
    try t.expectEqual(.gt, try values[2].order(&values[1]));
}

test "overlapping root windows compare on their intersection, even across open endpoints" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try Q.from(a, 0.5);
    const unit = try Q.from(a, 0x1p-59);
    var work: usize = 100000;
    // Units are 1/64 ulp. The first two isolators are (0,24) and
    // (20,64). The root 20 is at the other's excluded endpoint,
    // and no midpoint subdivision of (0,24) will ever hit it.
    var values: [3]algebra.RootValue = undefined;
    for ([_][2]i64{ .{ 20, 28 }, .{ 19, 22 }, .{ 19, 20 } }, &values, [_]usize{ 0, 1, 1 }) |pair, *v, i| {
        const l = try base.add(try unit.mul(try Q.fromInt(a, pair[0])));
        const r = try base.add(try unit.mul(try Q.fromInt(a, pair[1])));
        const p = try a.dupe(Q, &.{ try l.mul(r), (try l.add(r)).neg(), try Q.fromInt(a, 1) });
        const iso = try algebra.sturm.Isolation.init(a, t.allocator, p, &work);
        var dst: [2]Root = undefined;
        const roots = try iso.roots(0.5, std.math.nextAfter(f64, 0.5, 1), .distinct, &dst);
        v.* = try algebra.RootValue.init(iso, roots[i]);
    }
    const expected = [_]i32{ 20, 22, 20 };
    for (values, expected) |u, i| for (values, expected) |v, j| {
        var x = u;
        var y = v;
        try t.expectEqual(std.math.order(i, j), try x.order(&y));
    };
}

test "window isolation agrees with the full chain at endpoints, repeated and non-dyadic roots" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var work: usize = 100000;
    const x = try Q.fromInt(a, 1);
    const third = try x.div(try Q.fromInt(a, 3));
    const z = try Q.fromInt(a, 0);
    const tiny = try Q.from(a, std.math.floatTrueMin(f64));
    for ([_][]const Q{
        &.{ z, x.neg(), x },
        &.{ x, try Q.fromInt(a, -6), try Q.fromInt(a, 9) },
        &.{ third.neg(), x },
        &.{ z, tiny.neg(), x },
    }) |p| {
        var dst: [2]Root = undefined;
        var other: [2]Root = undefined;
        const local = try algebra.sturm.Isolation.window(a, t.allocator, p, &work, 0, 1, &dst);
        const full = try local.isolation.roots(0, 1, .multiplicities, &other);
        try t.expectEqual(full.len, local.roots.len);
        for (full, local.roots) |u, v| {
            try t.expectEqual(u.low, v.low);
            try t.expectEqual(u.high, v.high);
            var r = try algebra.RootValue.init(local.isolation, v);
            try t.expectEqual(.eq, try r.sign(p));
        }
    }
}

test "Sturm isolates repeated, endpoint, irrational and subnormal roots" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var remaining: usize = 100000;
    var out: [8]Root = undefined;
    // x (x-1)^2 (x^2-2)
    var p: [6]Q = undefined;
    for (&p, [_]f64{ 0, -2, 4, -1, -2, 1 }) |*q, n| q.* = try Q.from(a, n);
    const roots = try isolate(a, t.allocator, &p, -2, 2, &remaining, .multiplicities, &out);
    try t.expectEqual(4, roots.len);
    try t.expectEqual(-roots[0].high, roots[3].low);
    try t.expectEqual(0, roots[1].low);
    try t.expectEqual(1, roots[2].low);
    try t.expectEqual(2, roots[2].multiplicity.?);
    try t.expect(roots[2].exact());
    try t.expectEqual(std.math.nextAfter(f64, roots[3].low, 2), roots[3].high);
    try t.expect(@as(f128, roots[3].low) * roots[3].low < 2 and @as(f128, roots[3].high) * roots[3].high > 2);
    try t.expectEqual(2, (try isolate(a, t.allocator, &p, 0, 1, &remaining, .multiplicities, &out)).len);
    const tiny = std.math.floatTrueMin(f64);
    const small = [_]Q{ try Q.from(a, -tiny), try Q.from(a, 1) };
    try t.expectEqual(tiny, (try isolate(a, t.allocator, &small, -1, 1, &remaining, .multiplicities, &out))[0].low);
}

test "distinct parameters within one binary64 cell remain separate" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    // Bernstein controls 1, -1, 0, 4 give (3t-1)^2 exactly.
    var y: [4]Q = undefined;
    for (&y, [_]f64{ 1, -1, 0, 4 }) |*v, n| v.* = try .from(a, n);
    var p = try algebra.power.fromBernstein(3, y);
    p[0] = try p[0].sub(try Q.from(a, 0x1p-120));
    var out: [2]Root = undefined;
    var work: usize = 200000;
    const isolation = try algebra.sturm.Isolation.init(a, t.allocator, p[0..3], &work);
    const r = try isolation.roots(0, 1, .multiplicities, &out);
    try t.expectEqual(2, r.len);
    for (r) |root| try t.expectEqual(1, root.multiplicity.?);
    const one = try Q.from(a, 1);
    const delta = try Q.from(a, 0x1p-60);
    const three = try Q.from(a, 3);
    try t.expect(try contains(r[0], try (try one.sub(delta)).div(three)));
    try t.expect(try contains(r[1], try (try one.add(delta)).div(three)));
    try t.expect(!try r[1].local.?.low.less(r[0].local.?.high));
    const edge = [_]Q{ try delta.sub(one), three };
    try t.expect(try isolation.vanishes(r[0], &edge));
    try t.expect(!try isolation.vanishes(r[1], &edge));
    const fine = try isolation.refine(r[1], 64);
    try t.expect(try (try fine.high.sub(fine.low)).less(try Q.from(a, 0x1p-118)));
    var refined = r[1];
    refined.local = &fine;
    try t.expect(try contains(refined, try (try one.add(delta)).div(three)));
    work = 0;
    try t.expectError(error.WorkLimit, isolation.refine(r[1], 1));
}

fn contains(r: Root, x: Q) !bool {
    const b = r.local orelse return false;
    if (b.low.equal(b.high)) return x.equal(b.low);
    return try b.low.less(x) and try x.less(b.high);
}

test "adjacent endpoints surround three local roots with different multiplicities" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const P = algebra.power.Polynomial(16);
    const one = try Q.from(a, 1);
    const h = try Q.from(a, 0x1p-54);
    const times = [_]Q{ one, try one.add(h), try one.add(try Q.from(a, 0x1p-53)), try one.add(try h.mul(try Q.from(a, 3))), try Q.from(a, std.math.nextAfter(f64, 1, 2)) };
    const orders = [_]usize{ 1, 2, 3, 1, 2 };
    var p = try P.scalar(one);
    for (times, orders) |x, n| {
        const term = try P.init(a, 2, 1);
        term.c[0] = x.neg();
        term.c[1] = one;
        for (0..n) |_| p = try p.mul(term);
    }
    var work: usize = 200000;
    var out: [5]Root = undefined;
    const found = try isolate(a, t.allocator, p.c, 1, times[4].float(), &work, .multiplicities, &out);
    try t.expectEqual(5, found.len);
    for (found, times, orders, 0..) |r, x, n, i| {
        try t.expectEqual(n, r.multiplicity.?);
        if (i == 0 or i == 4) {
            try t.expect(r.exact() and r.local == null);
            try t.expectEqual(x.float(), r.low);
        } else try t.expect(try contains(r, x));
    }
    try t.expect(found[2].local.?.low.equal(found[2].local.?.high));
    try t.expectError(error.OutputTooSmall, isolate(a, t.allocator, p.c, 1, times[4].float(), &work, .distinct, out[0..4]));
}

fn deepCluster(gpa: std.mem.Allocator, allowance: usize) !void {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const d = try Q.from(a, 0x1p-500);
    const one = try Q.from(a, 1);
    // No binary64 cut between these roots. Hundreds of exact subdivisions
    // have empty siblings before the first separating cut.
    const x = try one.add(d);
    const y = try x.add(d);
    const p = [_]Q{ try x.mul(y), (try x.add(y)).neg(), one };
    var work = allowance;
    var out: [2]Root = undefined;
    const found = try isolate(a, gpa, &p, 1, std.math.nextAfter(f64, 1, 2), &work, .distinct, &out);
    try std.testing.expectEqual(2, found.len);
    try std.testing.expect(try contains(found[0], x));
    try std.testing.expect(try contains(found[1], y));
}

test "deep clusters release intermediate cuts and respect work and memory limits" {
    const t = std.testing;
    const capacity = 256 * 1024;
    var budget: algebra.Budget = .{ .child = t.allocator, .remaining = capacity };
    try deepCluster(budget.allocator(), 200000);
    try t.expectEqual(capacity, budget.remaining);
    try t.expectError(error.WorkLimit, deepCluster(budget.allocator(), 64));
    try t.expectEqual(capacity, budget.remaining);
    budget.remaining = 4096;
    try t.expectError(error.OutOfMemory, deepCluster(budget.allocator(), 200000));
    try t.expect(budget.exhausted);
    try t.expectEqual(4096, budget.remaining);
}

test "negative local coordinates between zero and the least subnormal" {
    const t = std.testing;
    var pool = std.heap.ArenaAllocator.init(t.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const tiny = -std.math.floatTrueMin(f64);
    const x = try (try Q.from(a, tiny)).mul(try Q.from(a, 0.75));
    const y = try (try Q.from(a, tiny)).mul(try Q.from(a, 0.25));
    const p = [_]Q{ try x.mul(y), (try x.add(y)).neg(), try Q.from(a, 1) };
    var work: usize = 1000;
    var out: [2]Root = undefined;
    const roots = try isolate(a, t.allocator, &p, tiny, -0.0, &work, .multiplicities, &out);
    try t.expectEqual(2, roots.len);
    try t.expect(try contains(roots[0], x));
    try t.expect(try contains(roots[1], y));
}
