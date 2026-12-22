//! A scalar over a normalized parameter box. The range follows executed
//! operations (for domain checks); the Bernstein model retains dependence
//! on the shared parameters. Its uncertainty includes the uniform remainder.
//! Neither representation is stored in an ordinary partition or VM value.
const std = @import("std");
const Bounds = @import("../algebra.zig").Bounds;
const expr = @import("../expr.zig");
const units = @import("../units.zig");
const ranges = @import("range.zig");
const bernstein = @import("bernstein.zig");

pub fn Bound(comptime dim: usize) type {
    // A product of two cubics, with bounded storage even for a deep DAG.
    const max_degree = 6;
    const P = @import("../algebra.zig").bernstein.Polynomial(dim, max_degree);
    const constrained = @import("../algebra.zig").constrained;
    return struct {
        const Self = @This();
        pub const Range = ranges.Range;
        pub const Error = ranges.Error;
        pub const Guard = constrained.Guard(dim, max_degree);
        pub const Constrained = constrained.Constrained(dim, max_degree);
        const eps = std.math.floatEps(f64);
        const inf = std.math.inf(f64);

        range: Range,
        poly: P,
        estimated: bool = false,

        pub inline fn copyInto(self: *const Self, out: *Self) void {
            out.range = self.range;
            self.poly.copyInto(&out.poly);
            out.estimated = self.estimated;
        }

        pub inline fn setConstant(self: *Self, value: f64) void {
            std.debug.assert(std.math.isFinite(value));
            self.range = .point(value);
            self.poly.net.setConstant(value);
            self.poly.uncertainty = 0;
            self.estimated = false;
        }

        pub inline fn setVariable(self: *Self, comptime axis: usize, lo: f64, hi: f64) void {
            if (lo == hi) return self.setConstant(lo);
            self.range = .{ .lo = lo, .hi = hi };
            self.poly.net.setAxis(axis, lo, hi);
            self.poly.uncertainty = 0;
            self.estimated = false;
        }

        pub fn constant(value: f64) Self {
            return .{ .range = .point(value), .poly = P.constant(value) catch unreachable };
        }

        pub fn variable(comptime axis: usize, lo: f64, hi: f64) Self {
            if (lo == hi) return constant(lo);
            return .{ .range = .{ .lo = lo, .hi = hi }, .poly = .variable(axis, lo, hi) };
        }

        pub fn interval(r: Range, estimated: bool) Self {
            const b = Bounds{ .low = r.lo, .high = r.hi };
            const center = b.midpoint();
            var result = constant(center);
            result.range = r;
            result.estimated = estimated;
            if (r.lo != r.hi) result.poly.uncertainty = b.radius(center);
            return result;
        }

        /// Alternatives use the same normalized axes even when each is
        /// valid only on a subset. No reachable input means no value.
        pub fn join(inputs: []const *const Self) ?Self {
            if (inputs.len == 0) return null;
            const first = inputs[0];
            if (inputs.len == 1) return first.*;
            var r = first.range;
            var degree = first.poly.net.degree;
            var estimated = first.estimated;
            for (inputs[1..]) |v| {
                r.lo = @min(r.lo, v.range.lo);
                r.hi = @max(r.hi, v.range.hi);
                estimated = estimated or v.estimated;
                inline for (&degree, v.poly.net.degree) |*n, d| n.* = @max(n.*, d);
            }
            // Scan ranges and provenance before attempting the polynomial.
            // They remain valid even if an ordinate cannot be enclosed.
            if (r.lo == r.hi) return interval(r, estimated);
            var hull = P.Hull.init(degree, &first.poly) catch return interval(r, estimated);
            for (inputs[1..]) |v| hull.include(&v.poly) catch return interval(r, estimated);
            return .{ .range = r, .poly = hull.finish(), .estimated = estimated };
        }

        fn enclosed(r: Range, p: P, estimated: bool) Self {
            if (r.lo == r.hi) return interval(r, estimated);
            const lo, const hi = p.net.hull();
            const narrowed: Range = .{
                .lo = @max(r.lo, std.math.nextAfter(f64, lo - p.uncertainty, -inf)),
                .hi = @min(r.hi, std.math.nextAfter(f64, hi + p.uncertainty, inf)),
            };
            if (narrowed.lo > narrowed.hi) return interval(r, true);
            return .{ .range = narrowed, .poly = p, .estimated = estimated };
        }

        pub fn isPoint(self: *const Self) bool {
            return self.range.lo == self.range.hi;
        }

        pub fn restrict(self: *const Self, comptime axis: usize, lo: f64, hi: f64, input_error: f64) !Self {
            return enclosed(self.range, try self.poly.restrict(axis, lo, hi, input_error), self.estimated);
        }

        /// A bound on the second derivative in the normalized [0,1] parameter.
        /// Account for rounding of both secant ends and the interior evaluation.
        pub fn secant(self: *const Self, output: Range, first: f64, last: f64, second: f64, evaluation_error: f64, estimated: bool) Self {
            const bend = second * 0.125;
            return self.withResidual(output, first, last, .{ .lo = -bend, .hi = bend }, 2 * evaluation_error, estimated);
        }

        /// Map each Bernstein ordinate through the same affine function. Shifting
        /// by the center of a one-sided remainder keeps its sign information.
        pub fn withResidual(self: *const Self, output: Range, first: f64, last: f64, residual: Range, slack: f64, estimated: bool) Self {
            const uncertain = estimated or self.estimated;
            const fallback = interval(output, uncertain);
            const width = self.range.hi - self.range.lo;
            if (!(width > 0) or !std.math.isFinite(width)) return fallback;
            const span = last - first;
            const shift = (residual.lo + residual.hi) * 0.5;
            const radius = (residual.hi - residual.lo) * 0.5;
            if (!(radius + slack < fallback.poly.uncertainty)) return fallback;
            var p: P = undefined;
            self.poly.copyInto(&p);
            var magnitude: f64 = 0;
            for (0..p.net.rows()) |i| for (p.net.rowMut(i)) |*c| {
                const u = (c.* - self.range.lo) / width;
                magnitude = @max(magnitude, @abs(u));
                c.* = first + span * u + shift;
                if (!std.math.isFinite(c.*)) return fallback;
            };
            const inherited = p.uncertainty / width;
            const scale = @abs(first) + @abs(last) + @abs(shift) + radius + slack + @abs(span) * (magnitude + inherited);
            const rounding = 32 * (eps * scale + std.math.floatMin(f64) * (1 + @abs(span) + magnitude + inherited));
            p.uncertainty = @abs(span) * inherited + radius + slack + rounding;
            if (!std.math.isFinite(p.uncertainty)) return fallback;
            return enclosed(output, p, uncertain);
        }

        /// When the ranges overlap, the two models still have the same
        /// normalized coordinates. Compare their difference's convex hull
        /// with the full error interval. No subtraction is executed in the
        /// scalar program. An unrepresentable model gives no evidence.
        pub fn compareModels(a: *const Self, op: expr.Comparison, b: *const Self) ?bool {
            std.debug.assert(!a.estimated and !b.estimated);
            var difference: P = undefined;
            a.poly.copyInto(&difference);
            difference.combine(.subtract, &b.poly) catch return null;
            const lo, const hi = difference.net.hull();
            const hull: Range = .{ .lo = lo, .hi = hi };
            const radius = difference.uncertainty;
            const decision = hull.compare(op, .{ .lo = -radius, .hi = radius }) orelse return null;
            return decision.truth;
        }

        /// A restricted extremum stores the active formula first. Retain its
        /// polynomial only when it wins throughout the box, including ties.
        pub fn extremum(a: *const Self, kind: expr.Extremum, b: *const Self) Self {
            const estimated = a.estimated or b.estimated;
            if (a.range.compare(kind.first(), b.range)) |selection| {
                if (selection.truth) {
                    var result: Self = undefined;
                    a.copyInto(&result);
                    result.estimated = estimated;
                    return result;
                }
            }
            return interval(.{ .lo = kind.apply(a.range.lo, b.range.lo), .hi = kind.apply(a.range.hi, b.range.hi) }, estimated);
        }

        pub fn unary(a: *const Self, op: units.Unary) Error!Self {
            const r = try Range.unary(op, a.range);
            if (a.isPoint()) return interval(r, a.estimated);
            const x = a.range.lo;
            const y = a.range.hi;
            switch (op) {
                .negate => {
                    var p: P = undefined;
                    a.poly.copyInto(&p);
                    for (0..p.net.rows()) |i| for (p.net.rowMut(i)) |*c| {
                        c.* = -c.*;
                    };
                    return enclosed(r, p, a.estimated);
                },
                .abs => {
                    if (x >= 0) {
                        var result: Self = undefined;
                        a.copyInto(&result);
                        return result;
                    }
                    if (y <= 0) return a.unary(.negate);
                },
                .sqrt => {
                    // Put s = sqrt(x), l = sqrt(lo), h = sqrt(hi). The exact
                    // secant residual (s-l)(h-s)/(h+l) peaks at s=(h+l)/2,
                    // including when the derivative at zero is unbounded.
                    const d = r.hi - r.lo;
                    const peak = (d / (r.hi + r.lo)) * (d * 0.25);
                    return a.withResidual(r, r.lo, r.hi, .{ .lo = 0, .hi = peak }, 16 * eps * r.hi, false);
                },
                .sin, .cos, .log, .log10 => {
                    const width = if (op == .sin or op == .cos) y - x else (y - x) / x;
                    const slack = 16 * eps * @max(1, @abs(r.lo), @abs(r.hi));
                    return a.secant(r, try op.scalar(x), try op.scalar(y), width * width, slack, true);
                },
                .floor, .ceil, .round => {},
            }
            return interval(r, a.estimated);
        }

        /// Keep a known scalar factor out of the polynomial and range
        /// product. The same enclosure and precision fallback still apply.
        pub fn scaled(self: *const Self, factor: f64) Error!Self {
            const r = try @call(.always_inline, Range.binary, .{ .multiply, Range.point(factor), self.range });
            if (r.lo == r.hi) return interval(r, self.estimated);
            const p = self.poly.scaled(factor) catch return interval(r, self.estimated);
            return enclosed(r, p, self.estimated);
        }

        pub fn binary(a: *const Self, op: units.Arithmetic, b: *const Self) Error!Self {
            if (op == .power) return power(a, b);
            const estimated = a.estimated or b.estimated;
            // Specialize the new consumer here. Sharing an out-of-line range
            // operation changes the recursive solver's hot loop (bench=expr).
            const r = try @call(.always_inline, Range.binary, .{ op, a.range, b.range });
            if (!std.math.isFinite(r.lo) or !std.math.isFinite(r.hi)) return error.Subdivide;
            if (r.lo == r.hi) return interval(r, estimated);
            if (op == .divide and !b.isPoint()) {
                const x = b.range.lo;
                const y = b.range.hi;
                // On a sign-stable interval the reciprocal's largest departure
                // occurs at the signed geometric mean. Evaluate its magnitude
                // in output units without forming x*y or a cubed denominator.
                const l = 1 / x;
                const h = 1 / y;
                const scale = @max(@abs(l), @abs(h));
                if (!std.math.isFinite(scale)) return interval(r, estimated);
                const delta = @sqrt(@abs(l)) - @sqrt(@abs(h));
                const residual = Range.hull(0, -std.math.copysign(delta * delta, x));
                const inverse = b.withResidual(.hull(l, h), l, h, residual, 24 * eps * scale, false);
                const p = a.poly.mul(&inverse.poly) catch return interval(r, estimated);
                return enclosed(r, p, estimated);
            }
            const p = bernstein.binary(P, op, &a.poly, &b.poly) catch return interval(r, estimated);
            return enclosed(r, p, estimated);
        }

        fn power(a: *const Self, b: *const Self) Error!Self {
            if (!b.isPoint()) return error.Unsupported;
            const n = b.range.lo;
            // The scalar interpreter accepts integral powers. For the small
            // nonnegative exponents that fit, Zig's pow multiplies normalized
            // significands and restores a power of two. At most n-1 roundings
            // (counting repeated factors), plus final subnormal rounding.
            const r = try @call(.always_inline, Range.binary, .{ .power, a.range, b.range });
            if (!std.math.isFinite(r.lo) or !std.math.isFinite(r.hi)) return error.Subdivide;
            if (n >= 0 and n <= max_degree) {
                const estimated = a.estimated or b.estimated;
                var p = P.constant(1) catch unreachable;
                for (0..@intFromFloat(n)) |_| p = p.mul(&a.poly) catch return interval(r, estimated);
                p.uncertainty += 8 * (eps * @max(@abs(r.lo), @abs(r.hi)) + std.math.floatMin(f64));
                return enclosed(r, p, estimated);
            }
            const x = a.range.lo;
            const y = a.range.hi;
            const l = std.math.pow(f64, x, n);
            const h = std.math.pow(f64, y, n);
            const width = (y - x) / (if (n > 0) @max(@abs(x), @abs(y)) else @min(@abs(x), @abs(y)));
            const m = @abs(n * (n - 1)) * @max(@abs(l), @abs(h)) * width * width;
            return a.secant(r, l, h, m, 16 * eps * @max(1, @abs(l), @abs(h)), true);
        }

        /// The same candidate is restricted to every proof subbox. Replacing
        /// its corners by samples of the function would prove a different fit.
        pub fn deviation(self: *const Self, corners: P.Corners, tolerance: f64) f64 {
            const low = std.mem.min(f64, &corners);
            const high = std.mem.max(f64, &corners);
            const box = std.math.nextAfter(f64, @max(@abs(self.range.lo - high), @abs(self.range.hi - low)), inf);
            if (box <= tolerance) return box;
            const difference = self.poly.residual(corners) catch return box;
            return @min(box, refine(&difference, 0, tolerance));
        }

        /// Guard-constrained deviation on the subset of the box where all
        /// polynomial guards hold. Identical to `deviation` when guards are empty.
        pub fn deviationConstrained(self: *const Self, corners: P.Corners, guards: []const Guard, tolerance: f64) f64 {
            if (guards.len == 0) return self.deviation(corners, tolerance);
            const low = std.mem.min(f64, &corners);
            const high = std.mem.max(f64, &corners);
            const box = std.math.nextAfter(f64, @max(@abs(self.range.lo - high), @abs(self.range.hi - low)), inf);
            if (box <= tolerance) return box;
            const difference = self.poly.residual(corners) catch return box;
            return @min(box, Constrained.maxAbs(&difference, guards, tolerance));
        }

        /// Tighten the scalar's range under polynomial guards, intersecting with
        /// the executed range. Returns null when infeasibility is proved.
        pub fn constrainedRange(self: *const Self, guards: []const Guard) ?Range {
            if (guards.len == 0) return self.range;
            const ext = Constrained.extremes(&self.poly, guards);
            if (ext.empty) return null;
            const lo = @max(self.range.lo, ext.lo);
            const hi = @min(self.range.hi, ext.hi);
            if (lo > hi) return null;
            return .{ .lo = lo, .hi = hi };
        }

        // One bisection per nonlinear axis, at most two leaves on an
        // interval and four on a rectangle. Children inherit the same
        // residual. Stop as soon as its hull suffices or its uncertainty
        // alone precludes proving the requested tolerance.
        inline fn refine(p: *const P, comptime axis: usize, tolerance: f64) f64 {
            if (axis == dim) return p.absoluteBound();
            if (p.net.degree[axis] < 2) return refine(p, axis + 1, tolerance);
            const bound = p.absoluteBound();
            if (bound <= tolerance or p.uncertainty >= tolerance) return bound;
            const halves = p.split(axis, 0.5) catch return bound;
            const a = refine(&halves[0], axis + 1, tolerance);
            const b = refine(&halves[1], axis + 1, tolerance);
            return @min(bound, @max(a, b));
        }
    };
}
