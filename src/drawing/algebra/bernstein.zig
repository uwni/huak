//! Bernstein coefficients on the unit interval. Each caller controls the
//! degree bound, accumulation order and representation of the error.
const std = @import("std");
const DD = @import("DoubleDouble.zig");

/// C(m,i) C(n,j) / C(m+n,i+j) is the coefficient of B_{i+j}^{m+n}
/// in B_i^m B_j^n. Elevation by n multiplies by the all-ones polynomial.
/// For m+n <= 56 every numerator fits exactly in a binary64 significand
/// (Vandermonde bounds it by the denominator). Only the division rounds.
pub fn Basis(comptime max_degree: usize) type {
    if (max_degree > 56) @compileError("Bernstein binomial coefficients must be exact in f64");
    return struct {
        const rows = table: {
            @setEvalBranchQuota(10000);
            var values: [max_degree + 1][max_degree + 1]f64 = @splat(@splat(0));
            for (0..values.len) |n| {
                values[n][0] = 1;
                for (1..n + 1) |k| values[n][k] = values[n - 1][k - 1] + values[n - 1][k];
            }
            break :table values;
        };

        pub inline fn binomial(n: usize, k: usize) f64 {
            std.debug.assert(k <= n and n <= max_degree);
            return rows[n][k];
        }

        pub inline fn weight(m: usize, i: usize, n: usize, j: usize) f64 {
            return binomial(m, i) * binomial(n, j) / binomial(m + n, i + j);
        }
    };
}

/// Affine iff the first differences agree. Compare their exact residuals
/// too. If a difference overflows, decline the certificate.
pub fn isAffine(coeff: []const f64) bool {
    std.debug.assert(coeff.len > 0);
    if (coeff.len == 1) return std.math.isFinite(coeff[0]);
    const first = DD.difference(coeff[1], coeff[0]);
    if (!std.math.isFinite(first.hi) or !std.math.isFinite(first.lo)) return false;
    for (2..coeff.len) |i| {
        if (!std.meta.eql(first, DD.difference(coeff[i], coeff[i - 1]))) return false;
    }
    return true;
}

/// All four basis functions at once for tensor grids and shared edges.
pub fn cubicWeights(s: f64) [4]f64 {
    const r = 1 - s;
    return .{ r * r * r, 3 * s * r * r, 3 * s * s * r, s * s * s };
}

pub fn cubicDerivatives(s: f64) [4]f64 {
    const r = 1 - s;
    return .{ -3 * r * r, 3 * r * (1 - 3 * s), 3 * s * (2 - 3 * s), 3 * s * s };
}

/// de Casteljau evaluation using the caller's nonempty scratch slice.
pub fn evaluateInPlace(comptime T: type, work: []T, t: T) T {
    std.debug.assert(work.len != 0);
    var n = work.len - 1;
    while (n > 0) : (n -= 1) {
        for (0..n) |i| work[i] = (1 - t) * work[i] + t * work[i + 1];
    }
    return work[0];
}

/// Compensated de Casteljau. Interpolate the error of each previous
/// level together with the tails of both new products and their sum.
/// Used for output coordinates only, never to certify a root count.
pub noinline fn compensated(values: anytype, t: f64) f64 {
    @setFloatMode(.strict);
    var p = values;
    var e: [values.len]f64 = @splat(0);
    const s = DD.difference(1, t);
    comptime var k = values.len - 1;
    inline while (k > 0) : (k -= 1) {
        inline for (0..k) |i| {
            const a = DD.product(s.hi, p[i]);
            const b = DD.product(t, p[i + 1]);
            const c = DD.sum(a.hi, b.hi);
            e[i] = (s.hi * e[i] + t * e[i + 1]) + ((s.lo * p[i] + a.lo) + (b.lo + c.lo));
            p[i] = c.hi;
        }
    }
    return p[0] + e[0];
}

/// Univariate Bernstein arithmetic with a uniform absolute error bound on
/// the ordinates. Products use convex weights, so cancellation never erases
/// the uncertainty inherited from earlier operations. No heap allocation.
pub fn Polynomial(comptime max_degree: usize) type {
    if (max_degree == 0) @compileError("the polynomial must accommodate the identity");
    const basis = Basis(max_degree);
    return struct {
        const Self = @This();
        coeff: [max_degree + 1]f64 = @splat(0),
        degree: usize = 0,
        uncertainty: f64 = 0,

        pub fn constant(value: f64) !Self {
            if (!std.math.isFinite(value)) return error.NonFinite;
            var result: Self = .{};
            result.coeff[0] = value;
            return result;
        }

        pub fn identity() Self {
            var result: Self = .{ .degree = 1 };
            result.coeff[1] = 1;
            return result;
        }

        fn magnitude(self: *const Self) f64 {
            var maximum: f64 = 0;
            for (self.coeff[0 .. self.degree + 1]) |v| maximum = @max(maximum, @abs(v));
            return maximum;
        }

        fn rounding(scale: f64, operations: usize) f64 {
            return 4 * @as(f64, @floatFromInt(operations)) * (std.math.floatEps(f64) * scale + std.math.floatMin(f64));
        }

        fn check(self: *const Self) !void {
            if (!std.math.isFinite(self.uncertainty)) return error.PrecisionRange;
            for (self.coeff[0 .. self.degree + 1]) |v| if (!std.math.isFinite(v)) return error.NonFinite;
        }

        /// Raise to at least the given degree, preserving the polynomial.
        pub fn elevate(self: *Self, degree: usize) !void {
            if (degree > max_degree) return error.DegreeLimit;
            self.raise(degree);
            try self.check();
        }

        fn raise(self: *Self, degree: usize) void {
            while (self.degree < degree) {
                self.uncertainty += rounding(self.magnitude() + self.uncertainty, 5);
                self.degree += 1;
                var k = self.degree;
                while (k > 0) : (k -= 1) {
                    const u = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(self.degree));
                    self.coeff[k] = u * self.coeff[k - 1] + (1 - u) * self.coeff[k];
                }
            }
        }

        pub fn combine(self: *Self, op: enum { add, subtract }, other: Self) !void {
            const degree = @max(self.degree, other.degree);
            self.raise(degree);
            var q = other;
            q.raise(degree);
            self.uncertainty += q.uncertainty + rounding(self.magnitude() + q.magnitude() + self.uncertainty + q.uncertainty, 2);
            for (0..degree + 1) |i| self.coeff[i] += if (op == .subtract) -q.coeff[i] else q.coeff[i];
            try self.check();
        }

        pub fn mul(p: *const Self, q: *const Self) !Self {
            const degree = p.degree + q.degree;
            if (degree > max_degree) return error.DegreeLimit;
            var product: Self = .{ .degree = degree };
            const m = p.magnitude();
            const n = q.magnitude();
            product.uncertainty = (m + p.uncertainty) * q.uncertainty + n * p.uncertainty +
                rounding((m + p.uncertainty) * (n + q.uncertainty), 5 * (degree + 1));
            for (0..p.degree + 1) |i| for (0..q.degree + 1) |j| {
                const weight = basis.weight(p.degree, i, q.degree, j);
                product.coeff[i + j] += weight * p.coeff[i] * q.coeff[j];
            };
            try product.check();
            return product;
        }

        pub fn divideByConstant(self: *Self, divisor: *const Self) !void {
            if (divisor.degree != 0) return error.NonConstantDivisor;
            const d = divisor.coeff[0];
            if (d == 0) return error.DivisionByZero;
            const lower = @abs(d) - divisor.uncertainty;
            if (lower <= 0) return error.PrecisionRange;
            const max_quotient = (self.magnitude() + self.uncertainty) / lower;
            self.uncertainty = (self.uncertainty + max_quotient * divisor.uncertainty) / lower + rounding(max_quotient, 3);
            for (self.coeff[0 .. self.degree + 1]) |*c| c.* /= d;
            try self.check();
        }
    };
}

test {
    _ = @import("bernstein_test.zig");
}
