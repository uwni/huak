//! Signs for finite input points. Coordinate construction and spatial
//! tolerances belong to the caller, never to a sign predicate.
const std = @import("std");
const Point = @import("geometry.zig").Point;
const DD = @import("algebra.zig").DoubleDouble;
const Order = std.math.Order;

/// Sign of (b-a) x (d-c). Reuse the first origin for a three-point turn.
/// The rounded differences alone need not determine the exact sign.
pub inline fn crossSign(a: Point, b: Point, c: Point, d: Point) Order {
    @setFloatMode(.strict);
    std.debug.assert(a.isFinite() and b.isFinite() and c.isFinite() and d.isFinite());
    const u = b.sub(a);
    const v = d.sub(c);
    const p = u.x * v.y;
    const q = u.y * v.x;
    const det = p - q;
    // Each product uses two subtractions and one multiplication. Including
    // the final subtraction, 8 unit roundoffs bound the error in terms of
    // the computed products. A subnormal difference is exact. The floor
    // covers gradual underflow of the products, bound and final subtraction.
    // An overflowing product makes the relative test inconclusive.
    if (@abs(det) > @max(0x1p-1018, 0x1p-50 * (@abs(p) + @abs(q)))) return std.math.order(det, 0);
    if ((u.x == 0 or v.y == 0) and (u.y == 0 or v.x == 0)) return .eq;
    // Equal leading products need only their FMA tails when all four
    // differences are exact. The unrounded products have <=106 bits and
    // magnitude >= 2^-969, so their last bit is no smaller than 2^-1074.
    if (p == q and @abs(p) >= 0x1p-968 and std.math.isFinite(p) and
        DD.difference(b.x, a.x).lo == 0 and DD.difference(b.y, a.y).lo == 0 and
        DD.difference(d.x, c.x).lo == 0 and DD.difference(d.y, c.y).lo == 0)
    {
        return std.math.order(DD.product(u.x, v.y).lo, DD.product(u.y, v.x).lo);
    }
    return std.math.order(wideCross(a, b, c, d), 0);
}

// Expand the determinant before subtracting coordinates. Each product of
// binary64 inputs needs at most 106 bits, with exponents in [-2148, 2048).
// Binary128 holds it exactly, including when a binary64 difference would
// overflow. Grow the nonoverlapping expansion in increasing magnitude by
// TwoSum, dropping zeros. At most eight terms, no allocator or recursion.
pub noinline fn wideCross(a: Point, b: Point, c: Point, d: Point) f128 {
    @setFloatMode(.strict);
    return wideSum(&.{
        @as(f128, b.x) * d.y, -@as(f128, b.y) * d.x, -@as(f128, a.x) * d.y, @as(f128, a.y) * d.x,
        @as(f128, a.x) * c.y, -@as(f128, a.y) * c.x, -@as(f128, b.x) * c.y, @as(f128, b.y) * c.x,
    });
}

/// The sign is exact for up to eight exact products of binary64
/// inputs. A single rounded sum can lose the only nonzero residual.
pub fn wideSum(products: []const f128) f128 {
    @setFloatMode(.strict);
    var terms: [8]f128 = undefined;
    std.debug.assert(products.len <= terms.len);
    var len: usize = 0;
    for (products) |term| {
        if (term == 0) continue;
        var head = term;
        var next: usize = 0;
        for (terms[0..len]) |part| {
            const pair = DD.twoSum(f128, head, part);
            if (pair.lo != 0) {
                terms[next] = pair.lo;
                next += 1;
            }
            head = pair.hi;
        }
        if (head != 0) {
            terms[next] = head;
            next += 1;
        }
        len = next;
    }
    // The leading component carries the exact sign. Keep the next
    // component as well when the magnitude is used for angular ratios.
    if (len == 0) return 0;
    return if (len == 1) terms[0] else terms[len - 1] + terms[len - 2];
}

test "cross sign agrees with rational determinants across the binary64 exponent range" {
    const t = std.testing;
    const Q = @import("algebra.zig").Rational;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var generator = std.Random.DefaultPrng.init(0xd01b_915c);
    const prng = generator.random();
    const inf = std.math.inf(f64);
    for (0..512) |i| {
        defer _ = arena.reset(.retain_capacity);
        var points: [4]Point = undefined;
        for (&points) |*p| {
            for ([_]*f64{ &p.x, &p.y }) |v| {
                const bits = prng.int(u64);
                const x: f64 = @bitCast(bits);
                v.* = if (std.math.isFinite(x)) x else 0;
            }
        }
        // Exact copies, neighboring components and arbitrary origin shifts.
        if (i % 4 == 0) points[2] = points[0];
        if (i % 4 == 1 or i % 4 == 2) {
            points[2] = points[0];
            points[3] = points[1];
            if (i % 4 == 2) points[3].x = std.math.nextAfter(f64, points[1].x, 0);
        }
        const a, const b, const c, const d = points;
        const u = try (try Q.from(allocator, b.x)).sub(try Q.from(allocator, a.x));
        const v = try (try Q.from(allocator, b.y)).sub(try Q.from(allocator, a.y));
        const x = try (try Q.from(allocator, d.x)).sub(try Q.from(allocator, c.x));
        const y = try (try Q.from(allocator, d.y)).sub(try Q.from(allocator, c.y));
        const det = try (try u.mul(y)).sub(try v.mul(x));
        const expected: Order = if (det.zero()) .eq else if (det.negative()) .lt else .gt;
        try t.expectEqual(expected, crossSign(a, b, c, d));
        try t.expectEqual(expected.invert(), crossSign(c, d, a, b));
    }
    const min = std.math.nextAfter(f64, 0, inf);
    const max = std.math.floatMax(f64);
    try t.expectEqual(.gt, crossSign(.{ .x = -max, .y = 0 }, .{ .x = max, .y = 0 }, .zero, .{ .x = 0, .y = min }));
}
