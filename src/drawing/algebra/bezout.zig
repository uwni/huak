//! Bézout subresultants on a univariate fiber. The coefficient ring
//! supports exact specialization at the other parameter. Only the signs
//! of its elements after specialization are needed, never their inverses.
//! See Yang & Yang, SresToolsNPB, and Ćurgus & Dijksma, A proof of the
//! main theorem on Bezoutians.
const std = @import("std");
const algebra = @import("../algebra.zig");

/// Determinants of trailing columns on each row subset, by expansion
/// in the first remaining column. For the low fixed degrees of a native
/// curve this shares the minors of every subresultant, using 2^n slots.
/// Inputs are ascending, trimmed jointly, with at least one leading
/// coefficient nonzero at every specialization under consideration.
pub fn Family(comptime T: type) type {
    return struct {
        const Self = @This();
        minors: []const T,
        full: []const T,

        pub fn init(a: std.mem.Allocator, gpa: std.mem.Allocator, f: []const T, g: []const T, one: T, remaining: *usize) !Self {
            std.debug.assert(f.len == g.len and f.len >= 2);
            const n = f.len - 1;
            if (n >= @bitSizeOf(usize)) return error.WorkLimit;
            const count = @as(usize, 1) << @intCast(n);
            // Number of matrix entries and of terms in all expansions.
            if (!algebra.takeWork(remaining, n * n) or n > remaining.* / (count / 2)) return error.WorkLimit;
            remaining.* -= n * (count / 2);
            const rows = try a.alloc(T, n * n);
            for (0..n) |i| {
                for (i..n) |j| {
                    // (y-x) B(x,y) = f(x)g(y)-g(x)f(y).
                    var v = try (try f[i].mul(g[j + 1])).sub(try g[i].mul(f[j + 1]));
                    if (i > 0 and j + 1 < n) v = try v.add(rows[(i - 1) * n + j + 1]);
                    rows[i * n + j] = v;
                    rows[j * n + i] = v;
                }
            }
            const minors = try a.alloc(T, count);
            minors[0] = one;
            // Products and partial sums have a single consumer. Keep
            // just the final minor in the coefficient arena.
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const tmp = scratch.allocator();
            for (1..count) |mask| {
                if (@popCount(mask) == 1) {
                    minors[mask] = rows[@as(usize, @ctz(mask)) * n + n - 1];
                    continue;
                }
                defer _ = scratch.reset(.retain_capacity);
                const col = n - @popCount(mask);
                var subset = mask;
                var positive = true;
                var value: ?T = null;
                while (subset != 0) : (subset &= subset - 1) {
                    const i = @ctz(subset);
                    const bit = subset & (~subset + 1);
                    const factor = rows[i * n + col];
                    const term = try (try factor.copy(tmp)).mul(try minors[mask ^ bit].copy(tmp));
                    value = if (value) |v| if (positive) try v.add(term) else try v.sub(term) else term;
                    positive = !positive;
                }
                minors[mask] = try value.?.copy(a);
            }
            return .{ .minors = minors, .full = f };
        }

        /// Vanishes iff both equations have a common root over the
        /// algebraic closure. Membership in a real interval is separate.
        pub fn resultant(self: Self) T {
            return self.minors[self.minors.len - 1];
        }

        /// Given a zero resultant, return a scalar multiple of the gcd
        /// on this fiber. The first input must retain its degree there.
        /// If H is the gcd of degree d, B = M_H B' M_H^t. Multiplication
        /// by H has an invertible trailing block and B' is nonsingular.
        /// Hence the largest nonzero trailing principal minor has size
        /// n-d. Replacing its first row with rows 0..d recovers H up to
        /// scale, by expansion along the first column of M_H.
        pub fn common(self: Self, a: std.mem.Allocator, root: anytype) ![]const T {
            const n = self.full.len - 1;
            for (1..n) |d| {
                const head = @as(usize, 1) << @intCast(d);
                const block = self.minors.len - head;
                if (try self.minors[block].signAt(root) == .eq) continue;
                const h = try a.alloc(T, d + 1);
                for (h, 0..) |*v, i| v.* = self.minors[(block ^ head) | (@as(usize, 1) << @intCast(i))];
                return h;
            }
            return self.full;
        }
    };
}

test "Bézout minors recover a repeated common factor independently of leading cancellation" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const R = algebra.Surd;
    const one = R.rational(try algebra.Rational.fromInt(a, 1));
    var budget: usize = 1000;
    // (s-1)^2 (s+2) and (s-1)^2 (s-3).
    var f: [4]R = undefined;
    var g: [4]R = undefined;
    for (&f, &g, [_]i64{ 2, -3, 0, 1 }, [_]i64{ -3, 7, -5, 1 }) |*p, *q, x, y| {
        p.* = .rational(try algebra.Rational.fromInt(a, x));
        q.* = .rational(try algebra.Rational.fromInt(a, y));
    }
    const b = try Family(R).init(a, t.allocator, &f, &g, one, &budget);
    try t.expectEqual(.eq, try b.resultant().sign());
    const h = try b.common(a, {});
    try t.expectEqual(3, h.len);
    try t.expectEqual(.eq, try h[2].order(h[0]));
    try t.expectEqual(.eq, try (try h[2].add(h[2])).order(try h[1].neg()));
    const same = try Family(R).init(a, t.allocator, &f, &f, one, &budget);
    try t.expectEqual(4, (try same.common(a, {})).len);
    budget = 0;
    try t.expectError(error.WorkLimit, Family(R).init(a, t.allocator, &f, &g, one, &budget));
}
