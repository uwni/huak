//! Straight RGBA interpolation on a parameter box and the bounds for
//! composing one stop pair with a scalar weight on that box.
const std = @import("std");
const Color = @import("Color.zig");
const Coordinate = @import("Coordinate.zig");
const Bound = @import("../expr/scalar_bound.zig").Bound;
const transform = @import("space.zig");
const transfer = @import("transfer.zig");
const eps = std.math.floatEps(f64);
const Scale = @import("sampling.zig").Scale;

/// Tensor-product interpolation of unit RGBA values on a finite, ordered
/// box. The original domain stays fixed throughout a proof.
pub fn Interpolant(comptime dim: usize) type {
    const Range = Bound(dim).Range;
    return struct {
        const Self = @This();
        pub const Point = if (dim == 1) f64 else [dim]f64;
        pub const Box = if (dim == 1) Range else [dim]Range;
        pub const Corners = [1 << dim]Color;

        domain: Box,
        colors: Corners,

        // One normalized fraction costs at most 4 eps (two differences
        // and a quotient, with exact subnormal differences or scaling
        // before overflow). Each partial derivative on the unit box is
        // at most one. A lerp adds three roundings. The four bilinear
        // terms each incur at most two complements and two products,
        // then three additions: 2*4 + 4*4 + 3 < 32 eps per evaluation.
        // Count both evaluation and restriction. Convex weights propagate
        // the largest corner error, independent of the number of corners.
        pub const rounding = 2 * (if (dim == 1) 16 else 32) * eps;

        fn unit(x: f64, axis: Range) f64 {
            std.debug.assert(axis.lo <= x and x <= axis.hi);
            // A collapsed axis selects its low face.
            if (x == axis.lo) return 0;
            if (x == axis.hi) return 1;
            return Coordinate.fraction(x, axis.lo, axis.hi);
        }

        pub fn at(self: *const Self, x: Point) Color {
            if (dim == 1) {
                // Preserve the stored endpoints even when a + (b - a) != b.
                if (x == self.domain.lo) return self.colors[0];
                if (x == self.domain.hi) return self.colors[1];
                return self.colors[0].lerp(self.colors[1], Coordinate.fraction(x, self.domain.lo, self.domain.hi));
            }
            return Color.bilinear(self.colors, unit(x[0], self.domain[0]), unit(x[1], self.domain[1]));
        }

        /// Values of this candidate at the corners of a closed subbox,
        /// in Bernstein net order. Never resample the source here.
        pub inline fn restrict(self: *const Self, box: Box) Corners {
            if (dim == 1) return .{ self.at(box.lo), self.at(box.hi) };
            // On the full rectangle the four samples are already stored.
            // A collapsed axis still needs the projection onto its low face.
            if (box[0].lo < box[0].hi and box[1].lo < box[1].hi and
                std.meta.eql(box, self.domain)) return self.colors;
            var uv: [2][2]f64 = undefined;
            inline for (self.domain, box, &uv) |axis, part, *pair| {
                pair.* = .{ unit(part.lo, axis), unit(part.hi, axis) };
            }
            return Color.bilinearCorners(self.colors, uv[0], uv[1]);
        }
    };
}

/// A restricted palette leaf can include a constant extension at either
/// end. Normalize with the same overflow rule as Coordinate.fraction.
pub fn fraction(x: anytype, positions: [2]f64) !@TypeOf(x) {
    const lo, const hi = positions;
    if (x.range.hi <= lo) return .interval(.point(0), x.estimated);
    if (x.range.lo >= hi) return .interval(.point(1), x.estimated);
    if (x.range.lo < lo or x.range.hi > hi) return .interval(.{
        .lo = if (x.range.lo <= lo) 0 else Coordinate.fraction(x.range.lo, lo, hi),
        .hi = if (x.range.hi >= hi) 1 else Coordinate.fraction(x.range.hi, lo, hi),
    }, x.estimated);
    const half = !std.math.isFinite(hi - lo);
    const a = if (half) lo / 2 else lo;
    const b = if (half) hi / 2 else hi;
    const input = if (half) try x.binary(.divide, .constant(2)) else x;
    return (try input.binary(.subtract, .constant(a))).binary(.divide, .constant(b - a));
}

pub fn LabRamp(comptime dim: usize) type {
    const T = Bound(dim);
    const Math = Color.Bounds(dim);
    const Channels = Math.Channels;
    const Box = transform.Transform(T);
    return struct {
        const Self = @This();
        pair: Scale.Pair,
        labs: [2][3]f64,
        light: if (dim == 1) [3]T else void,
        correction: [2][3]f64,

        fn lightChannels(labs: [2][3]f64, t: T) ![3]T {
            var endpoints: [2][3]T = undefined;
            for (&endpoints, labs) |*row, lab| {
                for (row, lab) |*x, v| x.* = .constant(v);
            }
            return Box.lightFromLab(try Box.interpolate(endpoints[0], endpoints[1], t));
        }

        pub fn init(pair: Scale.Pair) !Self {
            const colors = pair.colors;
            const left = transform.labComponents(colors[0]);
            const right = transform.labComponents(colors[1]);
            var correction: [2][3]f64 = undefined;
            for (&correction, colors, 0..) |*row, color, i| {
                const raw = transform.labMix(left, right, @floatFromInt(i), color.a);
                for (row, color.values()[0..3], raw.values()[0..3]) |*d, a, b| d.* = std.math.nextAfter(f64, @abs(a - b), std.math.inf(f64));
            }
            return .{
                .pair = pair,
                .labs = .{ left, right },
                .light = if (dim == 1) try lightChannels(.{ left, right }, .variable(0, 0, 1)) else {},
                .correction = correction,
            };
        }

        fn at(self: *const Self, x: f64) f64 {
            return Coordinate.fraction(x, self.pair.positions[0], self.pair.positions[1]);
        }

        pub fn sample(self: *const Self, x: f64) !Color {
            const t = self.at(x);
            const a, const b = self.pair.colors;
            if (t == 0) return a;
            if (t == 1) return b;
            return transform.labMix(self.labs[0], self.labs[1], t, try transform.Point.lerp(a.a, b.a, t));
        }

        pub fn evaluate(self: *const Self, interval: T.Range) !Channels {
            const a = self.at(interval.lo);
            const b = self.at(interval.hi);
            // The rounded fraction on this span and the chord between its
            // rounded endpoints each depart from the real fraction by O(eps).
            var weight = T.variable(0, a, b);
            weight.poly.uncertainty = 16 * eps;
            return self.compose(weight);
        }

        /// Affine weights restrict the prepared cubics. A nonlinear weight
        /// enters the same inverse transform before clipping and encoding.
        pub fn compose(self: *const Self, weight: T) !Channels {
            try Math.unit(&weight);
            if (weight.range.hi == 0) return Math.fixed(self.pair.colors[0]);
            if (weight.range.lo == 1) return Math.fixed(self.pair.colors[1]);
            const w = &weight.poly;
            var light: [3]T = undefined;
            if (dim == 1 and w.net.degree[0] == 1 and w.net.coeff[0] >= 0 and w.net.coeff[0] <= w.net.coeff[1] and w.net.coeff[1] <= 1) {
                for (&self.light, &light) |*p, *dest| dest.* = try p.restrict(0, w.net.coeff[0], w.net.coeff[1], w.uncertainty);
            } else {
                light = try lightChannels(self.labs, weight);
            }
            var result: Channels = undefined;
            for (light, 0..) |p, i| {
                result[i] = try transfer.encodedBound(p);
                if (weight.range.lo == 0) Math.include(&result[i], .constant(self.pair.colors[0].values()[i]), self.correction[0][i]);
                if (weight.range.hi == 1) Math.include(&result[i], .constant(self.pair.colors[1].values()[i]), self.correction[1][i]);
            }
            result[3] = try Math.interpolate(.constant(self.pair.colors[0].a), .constant(self.pair.colors[1].a), weight);
            return result;
        }
    };
}
