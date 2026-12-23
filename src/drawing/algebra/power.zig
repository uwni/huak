//! Dense rational coefficients in ascending powers, x varying fastest.
//! ny = 1 represents a univariate polynomial. Initialize the coefficients
//! once, then treat inputs as immutable: results can share their storage.
const std = @import("std");
const Q = @import("Rational.zig");
const Allocator = std.mem.Allocator;

/// Interval Horner for a nonempty polynomial on a nonnegative window.
/// The ordered coefficients can be rational, or exact expressions over
/// a fixed root of a different polynomial. Only two corners contribute
/// to an interval product even when the accumulator straddles zero.
pub fn enclose(comptime T: type, p: []const T, low: T, high: T, root: anytype) !struct { low: T, high: T } {
    var i = p.len - 1;
    var lo = p[i];
    var hi = lo;
    while (i > 0) {
        i -= 1;
        const neg_lo = if (T == Q) lo.negative() else try lo.signAt(root) == .lt;
        const neg_hi = if (T == Q) hi.negative() else try hi.signAt(root) == .lt;
        lo = try (try lo.mul(if (neg_lo) high else low)).add(p[i]);
        hi = try (try hi.mul(if (neg_hi) low else high)).add(p[i]);
    }
    return .{ .low = lo, .high = hi };
}

/// Convert Bernstein ordinates to ascending power coefficients using
/// successive forward differences at zero. Never round a coefficient.
pub fn fromBernstein(comptime degree: usize, line: [degree + 1]Q) ![degree + 1]Q {
    const Basis = @import("bernstein/root.zig").Basis(degree);
    var d = line;
    var out: [degree + 1]Q = undefined;
    for (0..degree + 1) |k| {
        const factor = Basis.binomial(degree, k);
        out[k] = if (factor == 1) d[0] else try d[0].mul(try Q.from(line[0].arena(), factor));
        for (0..degree - k) |i| d[i] = try d[i + 1].sub(d[i]);
    }
    return out;
}

/// The caller bounds each coefficient grid and controls total storage
/// (including big integers) through the scratch arena's backing allocator.
pub fn Polynomial(comptime max_coefficients: usize) type {
    if (max_coefficients == 0) @compileError("a polynomial needs at least one coefficient");
    const capacity = @min(max_coefficients, std.math.maxInt(usize) / @sizeOf(Q));
    return struct {
        const Self = @This();
        pub const Error = Allocator.Error || error{ CoefficientLimit, InvalidShape, NonFinite };
        nx: usize,
        ny: usize,
        c: []Q,

        pub fn arena(p: Self) Allocator {
            return p.c[0].arena();
        }

        pub fn copy(p: Self, a: Allocator) !Self {
            const row = try a.alloc(Q, p.c.len);
            for (row, p.c) |*dst, c| dst.* = try c.copy(a);
            return .{ .nx = p.nx, .ny = p.ny, .c = row };
        }

        fn allocate(a: Allocator, nx: usize, ny: usize) Error!Self {
            if (nx == 0 or ny == 0) return error.InvalidShape;
            if (nx > capacity / ny) return error.CoefficientLimit;
            return .{ .nx = nx, .ny = ny, .c = try a.alloc(Q, nx * ny) };
        }

        pub fn init(a: Allocator, nx: usize, ny: usize) Error!Self {
            const p = try allocate(a, nx, ny);
            @memset(p.c, try Q.fromInt(a, 0));
            return p;
        }

        pub fn scalar(q: Q) !Self {
            const c = try q.arena().alloc(Q, 1);
            c[0] = q;
            return .{ .nx = 1, .ny = 1, .c = c };
        }

        pub fn constant(a: Allocator, value: f64) !Self {
            return scalar(try Q.from(a, value));
        }

        pub fn get(p: Self, x: usize, y: usize) Q {
            std.debug.assert(x < p.nx and y < p.ny);
            return p.c[y * p.nx + x];
        }

        pub fn atMost(p: Self, max_x: usize, max_y: usize, total: usize) bool {
            for (p.c, 0..) |v, i| {
                const x = i % p.nx;
                const y = i / p.nx;
                if ((x > max_x or y > max_y or x + y > total) and !v.zero()) return false;
            }
            return true;
        }

        // Compact only fresh results. Inputs may still be borrowed by the caller.
        fn compact(p: Self) Self {
            var nx: usize = 1;
            var ny: usize = 1;
            for (p.c, 0..) |q, i| {
                if (q.zero()) continue;
                nx = @max(nx, i % p.nx + 1);
                ny = @max(ny, i / p.nx + 1);
            }
            if (nx != p.nx) for (1..ny) |j| {
                std.mem.copyForwards(Q, p.c[j * nx ..][0..nx], p.c[j * p.nx ..][0..nx]);
            };
            return .{ .nx = nx, .ny = ny, .c = p.c[0 .. nx * ny] };
        }

        pub fn add(x: Self, y: Self) !Self {
            if (x.c.len == 1 and x.c[0].zero()) return y;
            if (y.c.len == 1 and y.c[0].zero()) return x;
            const p = try init(x.arena(), @max(x.nx, y.nx), @max(x.ny, y.ny));
            for ([_]Self{ x, y }) |v| for (v.c, 0..) |q, i| {
                const dst = &p.c[i / v.nx * p.nx + i % v.nx];
                dst.* = try dst.add(q);
            };
            return p.compact();
        }

        pub fn mul(x: Self, y: Self) !Self {
            if (x.c.len == 1) {
                if (x.c[0].zero()) return x;
                if (x.c[0].one()) return y;
            }
            if (y.c.len == 1) {
                if (y.c[0].zero()) return y;
                if (y.c[0].one()) return x;
            }
            // Each dimension is bounded by maxInt(usize) / @sizeOf(Q), so
            // the sums fit. allocate checks the product before allocating.
            const p = try allocate(x.arena(), x.nx + y.nx - 1, x.ny + y.ny - 1);
            if (p.ny == 1 and x.nx > 1 and y.nx > 1 and try Q.convolve(x.arena(), x.c, y.c, p.c))
                return p.compact();
            @memset(p.c, try Q.fromInt(x.arena(), 0));
            for (x.c, 0..) |a, i| {
                if (a.zero()) continue;
                for (y.c, 0..) |b, j| {
                    if (b.zero()) continue;
                    const dst = &p.c[(i / x.nx + j / y.nx) * p.nx + i % x.nx + j % y.nx];
                    dst.* = try dst.add(try a.mul(b));
                }
            }
            return p.compact();
        }

        /// Compose t with the affine map v -> slope * v + intercept.
        pub fn affine(t: Self, slope: Q, intercept: Q) !Self {
            if (slope.zero()) return scalar(intercept);
            // t already satisfies this type's grid limit. Every slot will
            // be overwritten, so a prefabricated rational zero is unnecessary.
            const p = try allocate(t.arena(), t.nx, t.ny);
            for (t.c, p.c) |q, *out| out.* = try q.mul(slope);
            p.c[0] = try p.c[0].add(intercept);
            return p.compact();
        }
    };
}

/// Negative polynomial remainder up to positive scaling for sign chains.
pub fn negRemainder(a: Allocator, p: []const Q, q: []const Q) ![]const Q {
    if (p.len >= 5 or p[p.len - 1].n.toConst().bitCountAbs() > 128) {
        if (try Q.integers(a, p)) |x| {
            if (try Q.integers(a, q)) |y| return pseudoRemainder(a, x.coefficients, y.coefficients);
        }
    }
    var rem = try a.dupe(Q, p);
    while (rem.len >= q.len) {
        const factor = try rem[rem.len - 1].div(q[q.len - 1]);
        const shift = rem.len - q.len;
        for (q[0 .. q.len - 1], 0..) |c, j| rem[shift + j] = try rem[shift + j].sub(try factor.mul(c));
        rem = rem[0 .. rem.len - 1];
        while (rem.len > 0 and rem[rem.len - 1].zero()) rem = rem[0 .. rem.len - 1];
    }
    for (rem) |*v| v.* = v.neg();
    return rem;
}

// Multiply each division step by |lc(q)|. The sign is essential for
// Sturm variations. Removing positive content once per row bounds the
// coefficient growth without reducing a fraction at every operation.
fn pseudoRemainder(a: Allocator, p: []const Q, q: []const Q) ![]const Q {
    var rem = try a.dupe(Q, p);
    const leading = q[q.len - 1];
    const scale = if (leading.negative()) leading.neg() else leading;
    while (rem.len >= q.len) {
        const shift = rem.len - q.len;
        const last = rem[rem.len - 1];
        const factor = if (leading.negative()) last.neg() else last;
        rem = rem[0 .. rem.len - 1];
        for (rem, 0..) |*r, i| {
            r.* = try r.mul(scale);
            if (i >= shift) r.* = try r.sub(try factor.mul(q[i - shift]));
        }
        while (rem.len > 0 and rem[rem.len - 1].zero()) rem = rem[0 .. rem.len - 1];
    }
    try Q.primitive(rem);
    for (rem) |*v| v.* = v.neg();
    return rem;
}
