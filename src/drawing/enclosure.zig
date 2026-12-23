//! Color channels computed at a point, or enclosed across a domain.
//!
//! A composite of paints is a sum of products of their channels. Computed
//! with `Real`, it is the color at one point. Computed with `Enclosure`, it
//! encloses the color across the unit square of two parameters, or the unit
//! interval of the first, in affine arithmetic (Stolfi and de Figueiredo,
//! Self-Validated Numerical Methods and Applications, 1997) around a
//! polynomial in tensor-product Bernstein form: the polynomial, plus
//! unknowns in [-1, 1] with constant coefficients, plus an interval for the
//! rest. An unknown stands for one function across the domain, so where it
//! enters a composite twice the two terms cancel as they should; intervals
//! would count both. Sums and products of enclosures enclose the sums and
//! products of what they enclose.
//!
//! An enclosure bounds how far what it encloses strays from interpolating
//! its values at the corners: by how far the polynomial's coefficients lie
//! from those of that interpolation, which are its values at the points
//! (i / m, j / n) for degrees m and n, since the Bernstein polynomials sum to
//! one; plus what the rest ranges over, twice each unknown's coefficient and
//! the width of the interval.
const std = @import("std");

/// The highest degree in each parameter.
pub const max_degree = 6;
const Net = @import("algebra.zig").bernstein.Net;
/// How many unknowns an enclosure tracks.
pub const max_unknowns = 16;

/// A color whose channels share a scalar or polynomial representation.
pub fn Rgba(comptime T: type) type {
    return struct { r: T, g: T, b: T, a: T };
}

/// The channels of a color, as constants.
pub fn constants(comptime T: type, color: anytype) Rgba(T) {
    var result: Rgba(T) = undefined;
    constantsInto(T, color, &result);
    return result;
}

/// Writes the channels of a color as constants into `out`.
pub fn constantsInto(comptime T: type, color: anytype, out: *Rgba(T)) void {
    out.r.setConstant(color.r);
    out.g.setConstant(color.g);
    out.b.setConstant(color.b);
    out.a.setConstant(color.a);
}

/// A channel at a point.
pub const Real = struct {
    value: f64,

    pub fn constant(c: f64) Real {
        return .{ .value = c };
    }
    pub fn setConstant(self: *Real, c: f64) void {
        self.value = c;
    }
    pub fn add(a: Real, b: Real) Real {
        return .{ .value = a.value + b.value };
    }
    pub fn addInto(a: *const Real, b: *const Real, out: *Real) void {
        out.value = a.value + b.value;
    }
    pub fn sub(a: Real, b: Real) Real {
        return .{ .value = a.value - b.value };
    }
    pub fn complementInto(a: *const Real, out: *Real) void {
        out.value = 1 - a.value;
    }
    pub fn mul(a: Real, b: Real) Real {
        return .{ .value = a.value * b.value };
    }
    pub fn mulInto(a: *const Real, b: *const Real, out: *Real) void {
        out.value = a.value * b.value;
    }
    pub fn scaleInto(a: *const Real, k: f64, out: *Real) void {
        out.value = a.value * k;
    }
};

/// An affine enclosure with shared noise symbols. The residual interval
/// accounts for untracked terms and degree reduction. Unlike expr.Bound
/// this models compositing, not rounding of individual VM instructions.
pub fn Enclosure(comptime dim: usize) type {
    const Grid = Net(dim, max_degree);
    return struct {
        const Self = @This();
        net: Grid = undefined,
        unknown_mask: u16 = 0,
        low: f64 = 0,
        high: f64 = 0,
        unknowns: [max_unknowns]f64 = undefined,

        pub fn setConstant(self: *Self, c: f64) void {
            self.net.setConstant(c);
            self.clearError();
        }

        fn clearError(self: *Self) void {
            self.unknown_mask = 0;
            self.low = 0;
            self.high = 0;
        }

        pub fn constant(c: f64) Self {
            var result: Self = undefined;
            result.setConstant(c);
            return result;
        }

        pub fn setCorners(self: *Self, values: Grid.Corners) void {
            self.net.setCorners(values);
            self.clearError();
        }

        pub fn corners(values: Grid.Corners) Self {
            var result: Self = undefined;
            result.setCorners(values);
            return result;
        }

        pub fn variable(comptime axis: usize, start: f64, end: f64) Self {
            var result: Self = .{};
            result.net.setAxis(axis, start, end);
            return result;
        }

        /// Adds a function across the domain that ranges over [low, high]:
        /// unknown `index`, which must stand for no other.
        pub fn addUncertainty(self: *Self, index: usize, low: f64, high: f64) void {
            // Beyond the tracked independent symbols keep the full residual
            // interval. Reusing an earlier symbol could invent cancellation.
            if (index >= max_unknowns) {
                self.low += low;
                self.high += high;
                return;
            }
            const middle = (low + high) / 2;
            for (0..self.net.rows()) |i| for (self.net.rowMut(i)) |*value| {
                value.* += middle;
            };
            const flag: u16 = @as(u16, 1) << @intCast(index);
            const radius = (high - low) / 2;
            if ((self.unknown_mask & flag) != 0) {
                self.unknowns[index] += radius;
            } else {
                self.unknown_mask |= flag;
                self.unknowns[index] = radius;
            }
        }

        /// What it encloses plus a function across the domain that ranges over
        /// [low, high]: unknown `index`, which must stand for no other.
        pub fn uncertain(self: Self, index: usize, low: f64, high: f64) Self {
            var result = self;
            result.addUncertainty(index, low, high);
            return result;
        }

        pub fn add(a: Self, b: Self) Self {
            var result: Self = undefined;
            a.addInto(&b, &result);
            return result;
        }

        pub fn addInto(a: *const Self, b: *const Self, out: *Self) void {
            sumInto(a, b, false, out);
        }

        pub fn sub(a: Self, b: Self) Self {
            var result: Self = undefined;
            a.subInto(&b, &result);
            return result;
        }

        pub fn subInto(a: *const Self, b: *const Self, out: *Self) void {
            sumInto(a, b, true, out);
        }

        pub fn complementInto(a: *const Self, out: *Self) void {
            var one: Self = undefined;
            one.setConstant(1);
            one.subInto(a, out);
        }

        pub fn scale(a: Self, k: f64) Self {
            var result: Self = undefined;
            a.scaleInto(k, &result);
            return result;
        }

        pub fn scaleInto(a: *const Self, k: f64, out: *Self) void {
            a.net.scaleInto(k, &out.net);
            out.unknown_mask = a.unknown_mask;
            var mask = a.unknown_mask;
            while (mask != 0) {
                const bit: usize = @ctz(mask);
                mask &= mask - 1;
                out.unknowns[bit] = a.unknowns[bit] * k;
            }
            const ak0 = a.low * k;
            const ak1 = a.high * k;
            out.low = @min(ak0, ak1);
            out.high = @max(ak0, ak1);
        }

        /// Restrict the polynomial to its multilinear corner interpolant while
        /// enclosing the discarded residual. Preserve the existing uncertainties.
        fn reduced(self: *const Self) Self {
            var result = self.*;
            result.net.setCorners(self.net.corners());
            for (&result.net.degree, self.net.degree) |*d, n| d.* = @min(n, 1);
            const err = self.net.interpolationError();
            result.low -= err;
            result.high += err;
            return result;
        }

        /// With p and q
        /// the polynomials, s and t the unknowns' terms and i and j the
        /// intervals, (p + s + i)(q + t + j) is pq, plus p t + s q taken at the
        /// middles of p and q, plus intervals for p t + s q off those middles,
        /// for s t, and for the products with i and j.
        pub fn mul(a: Self, b: Self) Self {
            var result: Self = undefined;
            a.mulInto(&b, &result);
            return result;
        }

        pub fn mulInto(a: *const Self, b: *const Self, out: *Self) void {
            std.debug.assert(out != a and out != b);
            if (a.net.productDegree(&b.net) == null) {
                const left = a.reduced();
                const right = b.reduced();
                return left.mulInto(&right, out);
            }
            a.net.mulInto(&b.net, &out.net);
            const mask = a.unknown_mask | b.unknown_mask;
            const has_interval = a.low != 0 or a.high != 0 or b.low != 0 or b.high != 0;
            if (mask == 0 and !has_interval) {
                out.unknown_mask = 0;
                out.low = 0;
                out.high = 0;
                return;
            }
            const p = a.net.hull();
            const q = b.net.hull();
            const middles = [2]f64{ (p[0] + p[1]) / 2, (q[0] + q[1]) / 2 };
            const radii = [2]f64{ (p[1] - p[0]) / 2, (q[1] - q[0]) / 2 };
            var spreads: [2]f64 = .{ 0, 0 };
            out.unknown_mask = mask;
            var bits = mask;
            while (bits != 0) {
                const k: usize = @ctz(bits);
                const flag: u16 = @as(u16, 1) << @intCast(k);
                bits &= bits - 1;
                const s = if ((a.unknown_mask & flag) != 0) a.unknowns[k] else 0;
                const t = if ((b.unknown_mask & flag) != 0) b.unknowns[k] else 0;
                out.unknowns[k] = middles[0] * t + middles[1] * s;
                spreads[0] += @abs(s);
                spreads[1] += @abs(t);
            }
            const off = radii[0] * spreads[1] + radii[1] * spreads[0] + spreads[0] * spreads[1];
            var low = -off;
            var high = off;
            if (b.low != 0 or b.high != 0) {
                const term = times(.{ p[0] - spreads[0], p[1] + spreads[0] }, .{ b.low, b.high });
                low += term[0];
                high += term[1];
            }
            if (a.low != 0 or a.high != 0) {
                const term = times(.{ a.low, a.high }, .{ q[0] - spreads[1], q[1] + spreads[1] });
                low += term[0];
                high += term[1];
            }
            if ((a.low != 0 or a.high != 0) and (b.low != 0 or b.high != 0)) {
                const term = times(.{ a.low, a.high }, .{ b.low, b.high });
                low += term[0];
                high += term[1];
            }
            out.low = low;
            out.high = high;
        }

        pub fn interpolationError(self: *const Self) f64 {
            const largest = self.net.interpolationError();
            var rest = self.high - self.low;
            var mask = self.unknown_mask;
            while (mask != 0) {
                const k: usize = @ctz(mask);
                mask &= mask - 1;
                rest += 2 * @abs(self.unknowns[k]);
            }
            return largest + rest;
        }

        /// Same degree in each parameter, the polynomials added (or subtracted
        /// when `negate_b`), and the unknowns and the intervals too.
        fn sumInto(a: *const Self, b: *const Self, comptime negate_b: bool, out: *Self) void {
            a.net.sumInto(&b.net, negate_b, &out.net);
            const mask = a.unknown_mask | b.unknown_mask;
            out.unknown_mask = mask;
            var bits = mask;
            while (bits != 0) {
                const k: usize = @ctz(bits);
                const flag: u16 = @as(u16, 1) << @intCast(k);
                bits &= bits - 1;
                const av = if ((a.unknown_mask & flag) != 0) a.unknowns[k] else 0;
                const bv = if ((b.unknown_mask & flag) != 0) b.unknowns[k] else 0;
                out.unknowns[k] = if (negate_b) av - bv else av + bv;
            }
            if (negate_b) {
                out.low = a.low - b.high;
                out.high = a.high - b.low;
            } else {
                out.low = a.low + b.low;
                out.high = a.high + b.high;
            }
        }
    };
}

fn times(a: [2]f64, b: [2]f64) [2]f64 {
    const products = [4]f64{ a[0] * b[0], a[0] * b[1], a[1] * b[0], a[1] * b[1] };
    return .{ std.mem.min(f64, &products), std.mem.max(f64, &products) };
}

test {
    _ = @import("tests/enclosure.zig");
}
