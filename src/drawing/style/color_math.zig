//! Color construction and straight-alpha mixing. A channel is a number
//! or a bound over the caller's parameter domain. The model determines
//! the input constraints and transform, independently of that domain.
const std = @import("std");
const Color = @import("Color.zig");
const space = @import("space.zig");

pub fn Operations(comptime T: type) type {
    const point = T == f64;
    const Transform = space.Transform(T);
    return struct {
        pub const Channels = [4]T;
        // A point owns four numbers. Borrow immutable coefficient nets so
        // validation never has to stage a copy of the input channels.
        const Input = if (point) Channels else *const Channels;

        pub fn fixed(color: Color) Channels {
            var result: Channels = undefined;
            for (&result, color.values()) |*dest, x| dest.* = .constant(x);
            return result;
        }

        fn rgba(rgb: [3]T, alpha: T) Channels {
            return .{ rgb[0], rgb[1], rgb[2], alpha };
        }

        // Scalar expression inputs are finite. A box wholly outside a
        // constraint is invalid. Partial overlap requires a finer domain.
        fn require(x: *const T, comptime lo: f64, comptime hi: f64) !void {
            if (point) {
                if (!(x.* >= lo and x.* <= hi)) return error.InvalidColor;
            } else {
                if (x.range.hi < lo or x.range.lo > hi) return error.InvalidColor;
                if (x.range.lo < lo or x.range.hi > hi) return error.Subdivide;
            }
        }

        pub fn unit(x: *const T) !void {
            try require(x, 0, 1);
        }

        /// Inputs are in model order, hue in radians and straight alpha last.
        pub inline fn make(model: Color.Model, inputs: Channels) !Channels {
            return construct(false, model, if (point) inputs else &inputs);
        }

        /// A caller that already owns the four inputs can reuse their storage.
        /// Commit the three transformed components together after validation.
        pub inline fn convertInPlace(model: Color.Model, inputs: *Channels) !void {
            try construct(true, model, inputs);
        }

        // An immutable source writes its result once. With owned storage the
        // RGB identity needs no write and alpha stays in its original slot.
        fn construct(
            comptime in_place: bool,
            model: Color.Model,
            inputs: if (in_place) *Channels else Input,
        ) !(if (in_place) void else Channels) {
            try unit(&inputs[3]);
            const rgb = switch (model) {
                .rgb => {
                    for (inputs[0..3]) |*x| try unit(x);
                    if (in_place) return;
                    return if (point) inputs else inputs.*;
                },
                inline .hsl, .hsv => |m| blk: {
                    if (point and !std.math.isFinite(inputs[0])) return error.InvalidColor;
                    try unit(&inputs[1]);
                    try unit(&inputs[2]);
                    break :blk try Transform.cylindrical(m, inputs[0], inputs[1], inputs[2]);
                },
                .oklab => blk: {
                    try unit(&inputs[0]);
                    break :blk try Transform.fromLab(inputs[0..3].*);
                },
                .oklch => blk: {
                    try unit(&inputs[0]);
                    try require(&inputs[1], 0, std.math.floatMax(f64));
                    break :blk try Transform.fromLch(inputs[0], inputs[1], inputs[2]);
                },
            };
            // Bounds enclose computed colors and can extend past the gamut.
            // Validate actual output samples after conversion and clipping.
            if (point) for (&rgb) |*x| try unit(x);
            if (in_place) inputs[0..3].* = rgb else return rgba(rgb, inputs[3]);
        }

        pub fn include(dest: *T, endpoint: T, difference: f64) void {
            dest.range.lo = @min(dest.range.lo, endpoint.range.lo);
            dest.range.hi = @max(dest.range.hi, endpoint.range.hi);
            dest.poly.uncertainty += difference;
            dest.estimated = dest.estimated or endpoint.estimated;
        }

        /// At weight 1 the point evaluator returns the original endpoint.
        /// The interior expression can differ from it by two roundings.
        pub fn interpolate(a: anytype, b: @TypeOf(a), t: T) !T {
            var result = try Transform.lerp(a, b, t);
            if (!point) {
                if (t.range.hi == 1) include(&result, Transform.lift(b), 4 * std.math.floatEps(f64));
                result.range.lo = @max(0, result.range.lo);
                result.range.hi = @min(1, result.range.hi);
            }
            return result;
        }

        pub fn mix(a: Channels, b: Channels, weight: T, kind: Color.Space) !Channels {
            try unit(&weight);
            const lo = if (point) weight else weight.range.lo;
            const hi = if (point) weight else weight.range.hi;
            if (hi == 0) return a;
            if (lo == 1) return b;
            var result: Channels = undefined;
            if (kind == .rgb) {
                for (&result, a, b) |*x, l, r| x.* = try interpolate(l, r, weight);
                return result;
            }
            const first = try Transform.toLab(a[0..3].*);
            const last = try Transform.toLab(b[0..3].*);
            result = rgba(try Transform.mixLab(first, last, weight), try interpolate(a[3], b[3], weight));
            // A varying endpoint has no single round-trip correction.
            // Enclose both alternatives when a box reaches an exact stop.
            if (!point and (lo == 0 or hi == 1)) {
                for (result[0..3], a[0..3], b[0..3]) |*x, l, r| {
                    var box = x.range;
                    if (lo == 0) {
                        box.lo = @min(box.lo, l.range.lo);
                        box.hi = @max(box.hi, l.range.hi);
                    }
                    if (hi == 1) {
                        box.lo = @min(box.lo, r.range.lo);
                        box.hi = @max(box.hi, r.range.hi);
                    }
                    x.* = .interval(box, x.estimated or l.estimated or r.estimated);
                }
            }
            return result;
        }
    };
}
