//! Sufficient test for *all* roots of a Bernstein polynomial on [0,1].
//! Variation zero excludes interior roots. Variation one with nonzero
//! ends proves a unique simple crossing. A dyadic split owns its midpoint
//! once. No approximate root is accepted on an unclassified interval.
const std = @import("std");
const Ball = @import("Ball.zig");
const bernstein = @import("bernstein/root.zig");
const eps = std.math.floatEps(f64);

pub const Estimate = struct {
    t: f64,
    radius: f64 = 0,
    multiplicity: u8 = 1,
};

fn order(p: []const Ball, end: bool) u8 {
    var m: u8 = 0;
    while (m < p.len and p[if (end) p.len - 1 - m else m].sign() == .eq) m += 1;
    return m;
}

/// Null asks the caller to rebuild from the original inputs. Neither a
/// contact nor an identically-zero equation can be inferred from a failure.
pub fn solve(comptime n: usize, p: [n + 1]Ball, out: *[n]Estimate) ?[]const Estimate {
    var count: usize = 0;
    if ((p[0].sign() orelse return null) == .eq) {
        out[0] = .{ .t = 0, .multiplicity = order(&p, false) };
        count += 1;
    }
    if (!visit(n, p, 0, 1, out, &count)) return null;
    if ((p[n].sign() orelse return null) == .eq) {
        out[count] = .{ .t = 1, .multiplicity = order(&p, true) };
        count += 1;
    }
    return out[0..count];
}

fn visit(comptime n: usize, p: [n + 1]Ball, origin: f64, span: f64, out: *[n]Estimate, count: *usize) bool {
    var last: std.math.Order = .eq;
    var changes: usize = 0;
    for (p) |c| {
        const s = c.sign() orelse return false;
        if (s == .eq) continue;
        if (last != .eq and last != s) changes += 1;
        last = s;
    }
    if (changes == 0) return last != .eq;
    if (changes == 1 and p[0].value != 0 and p[n].value != 0) {
        const r = simple(n, p) orelse return false;
        const t = @mulAdd(f64, r.t, span, origin);
        if (t <= origin or t >= origin + span) return false;
        out[count.*] = .{ .t = t, .radius = r.radius * span + 2 * eps * t };
        count.* += 1;
        return true;
    }
    // The subdivision is only a filter. Bound its stack independently
    // from the exact isolator's precision and work allowance.
    if (span <= 0x1p-12) return false;
    var left: [n + 1]Ball = undefined;
    var right = p;
    for (0..n) |i| {
        left[i] = right[0];
        for (0..n - i) |j| right[j] = right[j].midpoint(right[j + 1]);
    }
    left[n] = right[0];
    const mid = origin + span * 0.5;
    if (!visit(n, left, origin, span * 0.5, out, count)) return false;
    if ((right[0].sign() orelse return false) == .eq) {
        out[count.*] = .{ .t = mid, .multiplicity = order(&right, false) };
        count.* += 1;
    }
    return visit(n, right, mid, span * 0.5, out, count);
}

// Newton only proposes a point. Two certified opposite signs around it
// prove the parameter enclosure. A poor proposal cannot alter root count.
fn simple(comptime n: usize, p: [n + 1]Ball) ?Estimate {
    @setFloatMode(.strict);
    var controls: [n + 1]f64 = undefined;
    var scale: f64 = 0;
    var error_bound: f64 = 0;
    for (&controls, p) |*v, c| {
        v.* = c.value;
        scale = @max(scale, @abs(c.value));
        error_bound = @max(error_bound, c.radius);
    }
    // Each de Casteljau step is convex, with at most three roundings
    // on a path (including 1-t). Accumulate the error across n levels.
    const bound = 2 * error_bound + (4 * n) * (eps * scale + std.math.floatMin(f64));
    var lo: f64 = 0;
    var hi: f64 = 1;
    var t: f64 = 0.5;
    for (0..24) |_| {
        var work = controls;
        var k: usize = n;
        while (k > 1) : (k -= 1) {
            for (0..k) |j| work[j] = (1 - t) * work[j] + t * work[j + 1];
        }
        const f = (1 - t) * work[0] + t * work[1];
        const d = @as(f64, n) * (work[1] - work[0]);
        if (!std.math.isFinite(f)) return null;
        if ((f < 0) == (p[0].value < 0)) lo = t else hi = t;
        const next = t - f / d;
        if (f == 0 or @abs(next - t) <= 2 * eps * t) {
            // The closer endpoint can become the origin on reversal.
            // Bound the error relative to either traversal's parameter.
            const radius = 256 * eps * @min(t, 1 - t);
            if (radius == 0 or t - radius <= 0 or t + radius >= 1) return null;
            var a = controls;
            var b = controls;
            const u = bernstein.evaluateInPlace(f64, &a, t - radius);
            const v = bernstein.evaluateInPlace(f64, &b, t + radius);
            if (@abs(u) > bound and @abs(v) > bound and (u < 0) != (v < 0) and std.math.isFinite(u) and std.math.isFinite(v))
                return .{ .t = t, .radius = radius + eps * t };
            // A distant control need not determine uncertainty here.
            // Re-evaluate just the two cuts with local rounding errors.
            const first = cut(n, p, t - radius) orelse return null;
            const last = cut(n, p, t + radius) orelse return null;
            if (first != .eq and last != .eq and first != last) return .{ .t = t, .radius = radius + eps * t };
            return null;
        }
        t = if (next > lo and next < hi) next else (lo + hi) * 0.5;
    }
    return null;
}

noinline fn cut(comptime n: usize, p: [n + 1]Ball, t: f64) ?std.math.Order {
    return evaluate(n, p, .{ .value = t }).sign();
}

pub fn evaluate(comptime n: usize, p: [n + 1]Ball, u: Ball) Ball {
    var work = p;
    const v = (Ball{ .value = 1 }).sub(u) catch unreachable;
    var k: usize = n;
    while (k > 0) : (k -= 1) {
        for (0..k) |i| {
            const a = v.mul(work[i]) catch unreachable;
            const b = u.mul(work[i + 1]) catch unreachable;
            work[i] = a.add(b) catch unreachable;
        }
    }
    return work[0];
}

test "Bernstein certificates agree with exact counts, orders and enclosures" {
    const algebra = @import("../algebra.zig");
    const t = std.testing;
    var prng = std.Random.DefaultPrng.init(0xe323822);
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    inline for (.{ 2, 3, 4, 6 }) |n| {
        var accepted: usize = 0;
        for (0..80) |_| {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            var input: [n + 1]Ball = undefined;
            var reference: [n + 1]algebra.Rational = undefined;
            for (&input, &reference) |*b, *q| {
                const x: f64 = @floatFromInt(prng.random().intRangeAtMost(i8, -10, 10));
                const y: f64 = @floatFromInt(prng.random().intRangeAtMost(i8, -10, 10));
                b.* = try (try Ball.from(a, x)).add(try .from(a, y * 0x1p-56));
                q.* = try (try algebra.Rational.from(a, x)).add(try .from(a, y * 0x1p-56));
            }
            var estimates: [n]Estimate = undefined;
            const fast = solve(n, input, &estimates) orelse continue;
            accepted += 1;
            const p = try algebra.power.fromBernstein(n, reference);
            var len = p.len;
            while (len > 0 and p[len - 1].zero()) len -= 1;
            var work: usize = 200000;
            var exact: [n]algebra.sturm.Root = undefined;
            const roots = try algebra.sturm.isolate(a, t.allocator, p[0..len], 0, 1, &work, .multiplicities, &exact);
            try t.expectEqual(roots.len, fast.len);
            for (roots, fast) |root, estimate| {
                try t.expectEqual(root.multiplicity.?, estimate.multiplicity);
                try t.expect(root.low >= estimate.t - estimate.radius and root.high <= estimate.t + estimate.radius);
            }
        }
        try t.expect(accepted >= 40);
    }
}

test "Bernstein split owns dyadic multiple roots and endpoints once" {
    const t = std.testing;
    var output: [3]Estimate = undefined;
    const cubic = [_]Ball{ .{ .value = -1 }, .{ .value = 1 }, .{ .value = -1 }, .{ .value = 1 } };
    const triple = solve(3, cubic, &output).?;
    try t.expectEqual(1, triple.len);
    try t.expectEqual(0.5, triple[0].t);
    try t.expectEqual(3, triple[0].multiplicity);
    const endpoints = solve(3, .{ .{ .value = 0 }, .{ .value = 0 }, .{ .value = 1 }, .{ .value = 0 } }, &output).?;
    try t.expectEqual(2, endpoints.len);
    try t.expectEqual(2, endpoints[0].multiplicity);
    try t.expectEqual(1, endpoints[1].multiplicity);
    try t.expectEqual(null, solve(3, @splat(.{ .value = 0 }), &output));
}
