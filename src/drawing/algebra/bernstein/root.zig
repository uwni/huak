//! Bernstein coefficients on the unit interval or square. Each caller controls the
//! degree bound, accumulation order and representation of the error.
const std = @import("std");
const DD = @import("../DoubleDouble.zig");
const Bounds = @import("../Bounds.zig");
const controls = @import("net.zig");

pub const Basis = controls.Basis;
pub const Net = controls.Net;
pub const evaluateInPlace = controls.evaluateInPlace;
pub const bilinear = controls.bilinear;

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

/// Uniform absolute error on a unit box. Operations along one axis take
/// convex combinations of parallel lines, so rounding is charged per
/// level, not per line. No storage for other axes or affine noise.
pub fn Polynomial(comptime dim: usize, comptime max_degree: usize) type {
    const Grid = Net(dim, max_degree);
    return struct {
        const Self = @This();
        pub const Corners = Grid.Corners;
        net: Grid = undefined,
        uncertainty: f64 = 0,

        pub inline fn copyInto(self: *const Self, out: *Self) void {
            self.net.copyInto(&out.net);
            out.uncertainty = self.uncertainty;
        }

        pub fn constant(value: f64) !Self {
            if (!std.math.isFinite(value)) return error.NonFinite;
            var result: Self = .{ .uncertainty = 0 };
            result.net.setConstant(value);
            return result;
        }

        pub fn variable(comptime axis: usize, lo: f64, hi: f64) Self {
            var result: Self = .{ .uncertainty = 0 };
            result.net.setAxis(axis, lo, hi);
            return result;
        }

        fn rounding(scale: f64, operations: usize) f64 {
            return 4 * @as(f64, @floatFromInt(operations)) * (std.math.floatEps(f64) * scale + std.math.floatMin(f64));
        }

        fn check(self: *const Self) !void {
            if (!std.math.isFinite(self.uncertainty)) return error.PrecisionRange;
            for (0..self.net.rows()) |i| for (self.net.row(i)) |v| {
                if (!std.math.isFinite(v)) return error.NonFinite;
            };
        }

        fn splitError(self: *const Self, comptime axis: usize, magnitude: f64) f64 {
            return self.uncertainty + rounding(magnitude + self.uncertainty, 4 * self.net.degree[axis]);
        }

        pub fn split(self: *const Self, comptime axis: usize, t: f64) ![2]Self {
            if (!(t >= 0 and t <= 1)) return error.PrecisionRange;
            const err = self.splitError(axis, self.net.magnitude());
            var left: Self = .{ .uncertainty = err };
            var right: Self = .{ .uncertainty = err };
            self.net.splitInto(axis, t, &left.net, &right.net);
            try left.check();
            try right.check();
            return .{ left, right };
        }

        /// Subtract the supplied multilinear interpolant. In particular,
        /// its corners may come from a larger proof domain.
        pub fn residual(self: *const Self, corners: Corners) !Self {
            var p: Self = undefined;
            self.copyInto(&p);
            var q: Self = .{ .uncertainty = 0 };
            q.net.setCorners(corners);
            try p.combine(.subtract, &q);
            return p;
        }

        pub inline fn absoluteBound(self: *const Self) f64 {
            return std.math.nextAfter(f64, self.net.magnitude() + self.uncertainty, std.math.inf(f64));
        }

        /// Map the selected axis to [lo,hi]. Twice the degree times the
        /// magnitude bounds the partial derivative on the entire box.
        pub fn restrict(self: *const Self, comptime axis: usize, lo: f64, hi: f64, input_error: f64) !Self {
            if (!(0 <= lo and lo <= hi and hi <= 1 and input_error >= 0)) return error.PrecisionRange;
            // Keep only the required half. In-place subdivision reads
            // one independent line at a time and preserves all degrees.
            const scale = self.net.magnitude();
            var p: Self = undefined;
            self.copyInto(&p);
            if (hi != 1) {
                p.uncertainty = p.splitError(axis, scale);
                p.net.splitInto(axis, hi, &p.net, null);
            }
            if (lo != 0) {
                p.uncertainty = p.splitError(axis, if (hi == 1) scale else p.net.magnitude());
                p.net.splitInto(axis, lo / hi, null, &p.net);
            }
            const n: f64 = @floatFromInt(self.net.degree[axis]);
            const drift = input_error + @as(f64, if (lo == 0) 0 else std.math.floatEps(f64));
            p.uncertainty += (2 * n * scale) * drift + rounding(scale + p.uncertainty, 3);
            try p.check();
            return p;
        }

        pub fn elevate(self: *Self, comptime axis: usize, degree: usize) !void {
            if (degree > max_degree) return error.DegreeLimit;
            self.raise(axis, degree);
            try self.check();
        }

        fn raise(self: *Self, comptime axis: usize, degree: usize) void {
            while (self.net.degree[axis] < degree) {
                self.uncertainty += rounding(self.net.magnitude() + self.uncertainty, 5);
                self.net.raiseOnce(axis);
            }
        }

        /// A hull on one normalized box. Choose the maximum degree along
        /// each axis before accumulating. Keep separate coefficient intervals
        /// until the last input so no intermediate uniform error is fed back.
        pub const Hull = struct {
            degree: Grid.Degree,
            cells: [Grid.capacity]Bounds = undefined,

            pub fn init(degree: Grid.Degree, first: *const Self) !Hull {
                for (degree) |n| if (n > max_degree) return error.DegreeLimit;
                var h: Hull = .{ .degree = degree };
                try h.accumulate(first, true);
                return h;
            }

            /// Discard this accumulator if any coefficient fails to fit.
            pub fn include(h: *Hull, p: *const Self) !void {
                try h.accumulate(p, false);
            }

            fn accumulate(h: *Hull, p: *const Self, comptime first: bool) !void {
                if (!(p.uncertainty >= 0)) return error.PrecisionRange;
                // An already aligned net is read directly, with no copy.
                var lifted: Self = undefined;
                const q = if (std.meta.eql(p.net.degree, h.degree)) p else blk: {
                    p.copyInto(&lifted);
                    inline for (h.degree, 0..) |n, axis| {
                        if (p.net.degree[axis] > n) return error.DegreeLimit;
                        lifted.raise(axis, n);
                    }
                    break :blk &lifted;
                };
                const e = q.uncertainty;
                var k: usize = 0;
                for (0..q.net.rows()) |i| for (q.net.row(i)) |c| {
                    const x = Bounds.point(c);
                    const b = if (e == 0) x else x.add(.{ .low = -e, .high = e });
                    if (!b.finite()) return error.PrecisionRange;
                    h.cells[k] = if (first) b else h.cells[k].hull(b);
                    k += 1;
                };
            }

            /// Nonnegative basis functions sum to one. The largest radius
            /// therefore bounds every convex combination of the ordinates.
            pub fn finish(h: *const Hull) Self {
                var p: Self = .{ .net = .{ .degree = h.degree } };
                var k: usize = 0;
                for (0..p.net.rows()) |i| for (p.net.rowMut(i)) |*c| {
                    const b = h.cells[k];
                    c.* = b.midpoint();
                    p.uncertainty = @max(p.uncertainty, b.radius(c.*));
                    k += 1;
                };
                // With finite endpoints the midpoint radius fits even for
                // [-max, max]. Opposite half-magnitudes either subtract
                // exactly (Sterbenz), or the smaller is at most half the
                // larger. Only the final outward step can exceed max.
                p.uncertainty = @min(p.uncertainty, std.math.floatMax(f64));
                return p;
            }
        };

        pub fn combine(self: *Self, op: enum { add, subtract }, other: *const Self) !void {
            var lifted: Self = undefined;
            var q: *const Self = other;
            inline for (0..dim) |axis| {
                const degree = @max(self.net.degree[axis], q.net.degree[axis]);
                self.raise(axis, degree);
                if (q.net.degree[axis] < degree) {
                    if (dim == 1 or q == other) {
                        other.copyInto(&lifted);
                        q = &lifted;
                    }
                    lifted.raise(axis, degree);
                }
            }
            self.uncertainty += q.uncertainty + rounding(self.net.magnitude() + q.net.magnitude() + self.uncertainty + q.uncertainty, 2);
            self.net.alignedSumInto(&q.net, op == .subtract, &self.net);
            try self.check();
        }

        inline fn productError(q: *const Self, degree: Grid.Degree, m: f64, error_m: f64) f64 {
            const n = q.net.magnitude();
            // Each output ordinate is a convex sum. Bound its number of
            // terms by the product of the result extents. Each extra axis
            // contributes a weight division and a multiplication.
            var terms: usize = 1;
            inline for (degree) |d| terms *= d + 1;
            return (m + error_m) * q.uncertainty + n * error_m +
                rounding((m + error_m) * (n + q.uncertainty), (3 + 2 * dim) * terms);
        }

        pub fn scaled(q: *const Self, factor: f64) !Self {
            var product: Self = .{ .uncertainty = q.productError(q.net.degree, @abs(factor), 0) };
            q.net.scaleZeroSumInto(factor, &product.net);
            try product.check();
            return product;
        }

        pub fn mul(p: *const Self, q: *const Self) !Self {
            const degree = p.net.productDegree(&q.net) orelse return error.DegreeLimit;
            var product: Self = .{ .uncertainty = q.productError(degree, p.net.magnitude(), p.uncertainty) };
            product.net.clear(degree);
            p.net.accumulateProduct(&q.net, &product.net);
            try product.check();
            return product;
        }

        pub fn divideByConstant(self: *Self, divisor: *const Self) !void {
            if (!divisor.net.isConstant()) return error.NonConstantDivisor;
            const d = divisor.net.coeff[0];
            if (d == 0) return error.DivisionByZero;
            const lower = @abs(d) - divisor.uncertainty;
            if (lower <= 0) return error.PrecisionRange;
            const max_quotient = (self.net.magnitude() + self.uncertainty) / lower;
            self.uncertainty = (self.uncertainty + max_quotient * divisor.uncertainty) / lower + rounding(max_quotient, 3);
            for (0..self.net.rows()) |i| for (self.net.rowMut(i)) |*c| {
                c.* /= d;
            };
            try self.check();
        }
    };
}

test {
    _ = @import("../../tests/algebra/bernstein.zig");
}
