//! Tensor-product Bernstein ordinates. Only active entries participate.
//! Dimensions and strides are static. Degrees are local to a value. The
//! caller owns the error terms and the policy on exceeding capacity.
const std = @import("std");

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

/// de Casteljau evaluation using the caller's nonempty scratch slice.
pub fn evaluateInPlace(comptime T: type, work: []T, t: T) T {
    std.debug.assert(work.len != 0);
    var n = work.len - 1;
    while (n > 0) : (n -= 1) {
        for (0..n) |i| work[i] = (1 - t) * work[i] + t * work[i + 1];
    }
    return work[0];
}

/// Bilinear interpolation of values at the corners, in 00, 01, 11, 10 order.
pub fn bilinear(corners: [4]f64, u: f64, v: f64) f64 {
    return (1 - u) * (1 - v) * corners[0] + (1 - u) * v * corners[1] + u * v * corners[2] + u * (1 - v) * corners[3];
}

pub fn Net(comptime dim: usize, comptime max_degree: usize) type {
    if (dim != 1 and dim != 2) @compileError("expected an interval or a rectangle");
    if (max_degree == 0) @compileError("the net must accommodate a linear factor");
    const Weights = Basis(max_degree);
    const width = max_degree + 1;
    const last = dim - 1;
    return struct {
        const Self = @This();
        pub const capacity = if (dim == 1) width else width * width;
        pub const Degree = [dim]usize;
        pub const Corners = [1 << dim]f64;

        coeff: [capacity]f64 = undefined,
        degree: Degree = @splat(0),

        /// Copy only active ordinates. One-dimensional nets fit in registers.
        pub inline fn copyInto(self: *const Self, out: *Self) void {
            if (dim == 1) {
                out.* = self.*;
                return;
            }
            out.degree = self.degree;
            if (self.degree[0] <= 1 and self.degree[1] <= 1) {
                out.coeff[0] = self.coeff[0];
                if (self.degree[1] != 0) out.coeff[1] = self.coeff[1];
                if (self.degree[0] != 0) {
                    out.coeff[width] = self.coeff[width];
                    if (self.degree[1] != 0) out.coeff[width + 1] = self.coeff[width + 1];
                }
                return;
            }
            const end = self.degree[0] * width + self.degree[1] + 1;
            @memcpy(out.coeff[0..end], self.coeff[0..end]);
        }

        /// Collapse each row and then the first axis. The active prefix is
        /// the only scratch needed for an interval.
        pub fn evaluate(self: *const Self, comptime T: type, point: [dim]T) T {
            var outer: [if (dim == 1) 1 else width]T = undefined;
            var line: [width]T = undefined;
            for (0..self.rows()) |i| {
                const src = self.row(i);
                for (src, 0..) |x, j| line[j] = @floatCast(x);
                outer[i] = evaluateInPlace(T, line[0..src.len], point[last]);
            }
            if (dim == 1) return outer[0];
            return evaluateInPlace(T, outer[0..self.rows()], point[0]);
        }

        pub fn setConstant(self: *Self, c: f64) void {
            self.degree = @splat(0);
            self.coeff[0] = c;
        }

        pub fn setLinear(self: *Self, a: f64, b: f64) void {
            self.setAxis(0, a, b);
        }

        pub fn setAxis(self: *Self, comptime axis: usize, a: f64, b: f64) void {
            self.degree = @splat(0);
            self.degree[axis] = 1;
            self.coeff[0] = a;
            self.coeff[stride(axis)] = b;
        }

        /// Consecutive corners around the square: 00, 01, 11, 10.
        pub fn setCorners(self: *Self, c: Corners) void {
            self.degree = @splat(1);
            self.coeff[0] = c[0];
            self.coeff[1] = c[1];
            if (dim == 2) {
                self.coeff[width + 1] = c[2];
                self.coeff[width] = c[3];
            }
        }

        pub fn corners(self: *const Self) Corners {
            const v = self.degree[last];
            if (dim == 1) return .{ self.coeff[0], self.coeff[v] };
            const u = self.degree[0] * width;
            return .{ self.coeff[0], self.coeff[v], self.coeff[u + v], self.coeff[u] };
        }

        inline fn stride(comptime axis: usize) usize {
            return if (axis == last) 1 else width;
        }

        /// Parallel coefficient lines crossing one axis. In one dimension
        /// this is exactly the single contiguous prefix.
        inline fn lines(self: *const Self, comptime axis: usize) usize {
            return if (dim == 1) 1 else self.degree[1 - axis] + 1;
        }

        inline fn offset(comptime axis: usize, i: usize) usize {
            return if (axis == last) i * width else i;
        }

        pub inline fn rows(self: *const Self) usize {
            return self.lines(last);
        }

        pub inline fn row(self: *const Self, i: usize) []const f64 {
            return self.coeff[i * width ..][0 .. self.degree[last] + 1];
        }

        pub inline fn rowMut(self: *Self, i: usize) []f64 {
            return self.coeff[i * width ..][0 .. self.degree[last] + 1];
        }

        pub fn isConstant(self: *const Self) bool {
            inline for (self.degree) |n| if (n != 0) return false;
            return true;
        }

        pub fn isMultilinear(self: *const Self) bool {
            inline for (self.degree) |n| if (n > 1) return false;
            return true;
        }

        pub fn hull(self: *const Self) [2]f64 {
            var lo = self.coeff[0];
            var hi = lo;
            for (0..self.rows()) |i| for (self.row(i)[@intFromBool(i == 0)..]) |v| {
                lo = @min(lo, v);
                hi = @max(hi, v);
            };
            return .{ lo, hi };
        }

        pub fn magnitude(self: *const Self) f64 {
            var maximum: f64 = 0;
            for (0..self.rows()) |i| for (self.row(i)) |v| {
                maximum = @max(maximum, @abs(v));
            };
            return maximum;
        }

        /// Check the per-axis budget before allocating or writing a product.
        pub inline fn productDegree(a: *const Self, b: *const Self) ?Degree {
            var result: Degree = undefined;
            inline for (0..dim) |axis| {
                result[axis] = a.degree[axis] + b.degree[axis];
                if (result[axis] > max_degree) return null;
            }
            return result;
        }

        /// Each line is copied before writing. Either output can reuse the
        /// input, and a null destination drops that side at compile time.
        pub inline fn splitInto(self: *const Self, comptime axis: usize, t: f64, left: ?*Self, right: ?*Self) void {
            std.debug.assert(left != right);
            const n = self.degree[axis];
            const step = stride(axis);
            if (left) |l| l.degree = self.degree;
            if (right) |r| r.degree = self.degree;
            for (0..self.lines(axis)) |k| {
                const base = offset(axis, k);
                var work: [width]f64 = undefined;
                // A contiguous row fits a fixed-size copy. Arithmetic below
                // uses only its active prefix. Columns gather by stride.
                if (step == 1) {
                    work = self.coeff[base..][0..width].*;
                } else {
                    for (0..n + 1) |i| work[i] = self.coeff[base + i * step];
                }
                for (0..n + 1) |i| {
                    if (left) |l| l.coeff[base + i * step] = work[0];
                    if (right) |r| r.coeff[base + (n - i) * step] = work[n - i];
                    for (0..n - i) |j| work[j] = (1 - t) * work[j] + t * work[j + 1];
                }
            }
        }

        /// Elevate once by adjacent convex combinations. Never access the
        /// inactive ordinate beyond the old end, even with a zero weight.
        pub fn raiseOnce(self: *Self, comptime axis: usize) void {
            const n = self.degree[axis] + 1;
            std.debug.assert(n <= max_degree);
            const step = stride(axis);
            for (0..self.lines(axis)) |i| {
                const start = offset(axis, i);
                const p = self.coeff[start..];
                p[n * step] = p[(n - 1) * step];
                var k = n - 1;
                while (k > 0) : (k -= 1) {
                    const t = @as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(n));
                    p[k * step] = t * p[(k - 1) * step] + (1 - t) * p[k * step];
                }
            }
            self.degree[axis] = n;
        }

        /// Maximum absolute second derivative of the polynomial, never
        /// of an arbitrary function within a uniform remainder.
        pub fn curvature(self: *const Self, comptime axis: usize) f64 {
            const n = self.degree[axis];
            if (n < 2) return 0;
            const step = stride(axis);
            var limit: f64 = 0;
            for (0..self.lines(axis)) |i| {
                const p = self.coeff[offset(axis, i)..];
                for (0..n - 1) |j| {
                    limit = @max(limit, @abs(p[(j + 2) * step] - 2 * p[(j + 1) * step] + p[j * step]));
                }
            }
            return @as(f64, @floatFromInt(n * (n - 1))) * limit;
        }

        /// The corner interpolant has ordinates L(i/m,j/n) at the net's
        /// own degrees. On an inactive axis both corners agree. This
        /// measures the polynomial alone, without any enclosure remainder.
        pub fn interpolationError(self: *const Self) f64 {
            if (self.isMultilinear()) return 0;
            const c = self.corners();
            const m = self.degree[0];
            const n = self.degree[last];
            const inv_m = if (m == 0) 0 else 1.0 / @as(f64, @floatFromInt(m));
            const inv_n = if (n == 0) 0 else 1.0 / @as(f64, @floatFromInt(n));
            var largest: f64 = 0;
            for (0..self.rows()) |i| {
                const u = @as(f64, @floatFromInt(i)) * inv_m;
                for (self.row(i), 0..) |x, j| {
                    const v = @as(f64, @floatFromInt(j)) * inv_n;
                    const y = if (dim == 1) (1 - v) * c[0] + v * c[1] else bilinear(c, u, v);
                    largest = @max(largest, @abs(x - y));
                }
            }
            return largest;
        }

        /// Restrict the low endpoint first to follow the geometry of a
        /// clipped patch. Only the selected lines are reparameterized.
        pub fn trim(self: *const Self, comptime axis: usize, limits: [2]f64) Self {
            const lo, const hi = limits;
            std.debug.assert(lo >= 0 and lo <= hi and hi <= 1);
            if (lo == 0 and hi == 1) return self.*;
            var part: Self = undefined;
            if (lo == 0) {
                self.splitInto(axis, hi, &part, null);
            } else {
                self.splitInto(axis, lo, null, &part);
                if (hi < 1) part.splitInto(axis, (hi - lo) / (1 - lo), &part, null);
            }
            return part;
        }

        pub fn scaleInto(self: *const Self, factor: f64, out: *Self) void {
            self.scale(factor, out, .write);
        }

        /// A degree-zero factor contributes one term of weight one to
        /// every active ordinate. Keep the sum's initial +0 for signed zeros.
        pub fn scaleZeroSumInto(self: *const Self, factor: f64, out: *Self) void {
            self.scale(factor, out, .zero_sum);
        }

        inline fn scale(self: *const Self, factor: f64, out: *Self, comptime mode: enum { write, zero_sum }) void {
            out.degree = self.degree;
            for (0..self.rows()) |i| for (self.row(i), out.rowMut(i)) |c, *v| {
                const term = c * factor;
                v.* = if (mode == .zero_sum) 0.0 + term else term;
            };
        }

        pub fn complementInto(self: *const Self, out: *Self) void {
            out.degree = self.degree;
            for (0..self.rows()) |i| for (self.row(i), out.rowMut(i)) |c, *v| {
                v.* = 1 - c;
            };
        }

        pub fn addInto(a: *const Self, b: *const Self, out: *Self) void {
            a.sumInto(b, false, out);
        }

        /// Both inputs are elevated before the result is written. An
        /// already aligned input can alias the output.
        pub fn sumInto(a: *const Self, b: *const Self, comptime subtract: bool, out: *Self) void {
            if (std.meta.eql(a.degree, b.degree)) {
                out.degree = a.degree;
                return a.alignedSumInto(b, subtract, out);
            }
            if (a.isConstant() or b.isConstant()) {
                const left = a.isConstant();
                const src = if (left) b else a;
                const value = if (left) a.coeff[0] else b.coeff[0];
                out.degree = src.degree;
                for (0..src.rows()) |i| for (src.row(i), out.rowMut(i)) |x, *dest| {
                    dest.* = if (!subtract) x + value else if (left) value - x else x - value;
                };
                return;
            }
            var degree: Degree = undefined;
            inline for (0..dim) |k| degree[k] = @max(a.degree[k], b.degree[k]);
            var x_buf: Self = undefined;
            var y_buf: Self = undefined;
            const x = a.atDegree(degree, &x_buf);
            const y = b.atDegree(degree, &y_buf);
            out.degree = degree;
            x.alignedSumInto(y, subtract, out);
        }

        pub inline fn alignedSumInto(a: *const Self, b: *const Self, subtract: bool, out: *Self) void {
            for (0..out.rows()) |i| for (a.row(i), b.row(i), out.rowMut(i)) |x, y, *v| {
                v.* = if (subtract) x - y else x + y;
            };
        }

        inline fn atDegree(a: *const Self, target: Degree, buf: *Self) *const Self {
            if (std.meta.eql(a.degree, target)) return a;
            var extra: Degree = undefined;
            inline for (0..dim) |k| extra[k] = target[k] - a.degree[k];
            buf.clear(target);
            a.accumulate(extra, null, buf);
            return buf;
        }

        pub fn clear(self: *Self, degree: Degree) void {
            self.degree = degree;
            if (dim == 1) {
                @memset(&self.coeff, 0);
                return;
            }
            const end = offset(last, self.rows() - 1) + degree[last] + 1;
            @memset(self.coeff[0..end], 0);
        }

        pub fn mulInto(a: *const Self, b: *const Self, out: *Self) void {
            std.debug.assert(a != out and b != out);
            if (a.isConstant()) return b.scaleInto(a.coeff[0], out);
            if (b.isConstant()) return a.scaleInto(b.coeff[0], out);
            out.clear(a.productDegree(b).?);
            a.accumulateProduct(b, out);
        }

        /// Add to an initialized net of the product degree. A fresh
        /// polynomial can use its zero-initialized coefficients directly.
        pub inline fn accumulateProduct(a: *const Self, b: *const Self, out: *Self) void {
            std.debug.assert(a != out and b != out and std.meta.eql(a.productDegree(b).?, out.degree));
            a.accumulate(b.degree, b, out);
        }

        /// Product weights separate by axis. Null denotes the all-ones
        /// polynomial, i.e. degree elevation. Hoist each outer weight out
        /// of the contiguous convolution without reordering the products.
        inline fn accumulate(a: *const Self, right: Degree, b: ?*const Self, out: *Self) void {
            const nr = if (dim == 1) 1 else right[0] + 1;
            const m = a.degree[last];
            const n = right[last];
            for (0..a.rows()) |i| for (0..nr) |j| {
                const outer = if (dim == 1) 1 else Weights.weight(a.degree[0], i, right[0], j);
                for (a.row(i), 0..) |c, k| {
                    const x = c * outer;
                    for (0..n + 1) |l| {
                        const w = Weights.weight(m, k, n, l);
                        const y = if (b) |p| p.coeff[j * width + l] else 1;
                        out.coeff[(i + j) * width + k + l] += if (dim == 1) w * x * y else x * y * w;
                    }
                }
            };
        }
    };
}
