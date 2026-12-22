//! Evaluate each color transform with scalars or bounds. A row always
//! accumulates left to right in the order used for point sampling.
const std = @import("std");
const transfer = @import("transfer.zig");
const Color = @import("Color.zig");

pub const Point = Transform(f64);

pub fn labComponents(c: Color) [3]f64 {
    return Point.toLab(.{ c.r, c.g, c.b }) catch unreachable;
}

pub fn labMix(first: [3]f64, last: [3]f64, t: f64, alpha: f64) Color {
    const rgb = Point.mixLab(first, last, t) catch unreachable;
    return .{ .r = rgb[0], .g = rgb[1], .b = rgb[2], .a = alpha };
}

// Björn Ottosson's D65 linear-sRGB ↔ Oklab matrices (2021 revision).
// https://bottosson.github.io/posts/oklab/
const Matrix = [3][3]f64;
const rgb_lms: Matrix = .{
    .{ 0.4122214708, 0.5363325363, 0.0514459929 },
    .{ 0.2119034982, 0.6806995451, 0.1073969566 },
    .{ 0.0883024619, 0.2817188376, 0.6299787005 },
};
const roots_lab: Matrix = .{
    .{ 0.2104542553, 0.7936177850, -0.0040720468 },
    .{ 1.9779984951, -2.4285922050, 0.4505937099 },
    .{ 0.0259040371, 0.7827717662, -0.8086757660 },
};
const lab_roots: Matrix = .{
    .{ 1, 0.3963377774, 0.2158037573 },
    .{ 1, -0.1055613458, -0.0638541728 },
    .{ 1, -0.0894841775, -1.2914855480 },
};
const lms_rgb: Matrix = .{
    .{ 4.0767416621, -3.3077115913, 0.2309699292 },
    .{ -1.2684380046, 2.6097574011, -0.3413193965 },
    .{ -0.0041960863, -0.7034186147, 1.7076147010 },
};

// Keep the pair in one kernel. The compiler may use a combined sincos
// whose last bit differs from two independent library calls. A fixed hue
// must have exactly the same direction in the point and bound evaluators.
noinline fn direction(angle: f64) @Vector(2, f64) {
    return .{ @cos(angle), @sin(angle) };
}

pub fn Transform(comptime T: type) type {
    return struct {
        const Triple = [3]T;
        pub fn lift(x: anytype) T {
            return if (T == f64 or @TypeOf(x) == T) x else .constant(x);
        }

        // The transform fixes each operator. Specialize before passing a
        // whole coefficient net through the dynamic arithmetic dispatcher.
        fn add(a: T, b: T) !T {
            return if (T == f64) a + b else @call(.always_inline, T.binary, .{ &a, .add, &b });
        }
        fn sub(a: T, b: T) !T {
            return if (T == f64) a - b else @call(.always_inline, T.binary, .{ &a, .subtract, &b });
        }
        fn mul(a: anytype, b: T) !T {
            if (T == f64) return a * b;
            if (@TypeOf(a) == f64) return b.scaled(a);
            return @call(.always_inline, T.binary, .{ &a, .multiply, &b });
        }
        fn apply(comptime matrix: Matrix, v: Triple) !Triple {
            var out: Triple = undefined;
            inline for (matrix, &out) |row, *x| {
                const first = if (row[0] == 1) v[0] else try mul(row[0], v[0]);
                x.* = try add(try add(first, try mul(row[1], v[1])), try mul(row[2], v[2]));
            }
            return out;
        }

        pub fn toLab(rgb: Triple) !Triple {
            var light: Triple = undefined;
            inline for (rgb, &light) |c, *l| l.* = if (T == f64) transfer.linear(c) else transfer.linearBound(c);
            var roots = try apply(rgb_lms, light);
            inline for (&roots) |*x| x.* = if (T == f64) std.math.cbrt(x.*) else transfer.cubeRootBound(x.*);
            return apply(roots_lab, roots);
        }

        pub fn lightFromLab(lab: Triple) !Triple {
            var lms = try apply(lab_roots, lab);
            for (&lms) |*x| x.* = try mul(try mul(x.*, x.*), x.*);
            return apply(lms_rgb, lms);
        }

        pub fn fromLab(lab: Triple) !Triple {
            var rgb = try lightFromLab(lab);
            inline for (&rgb) |*x| x.* = if (T == f64) transfer.encoded(x.*) else try transfer.encodedBound(x.*);
            return rgb;
        }

        fn hueDirection(hue: T) !struct { T, T } {
            if (T != f64 and !hue.isPoint()) return .{ try hue.unary(.cos), try hue.unary(.sin) };
            const v = direction(if (T == f64) hue else hue.range.lo);
            if (T == f64) return .{ v[0], v[1] };
            return .{ .interval(.point(v[0]), hue.estimated), .interval(.point(v[1]), hue.estimated) };
        }

        pub fn fromLch(l: T, c: T, hue: T) !Triple {
            const cosine, const sine = try hueDirection(hue);
            return fromLab(.{ l, try mul(c, cosine), try mul(c, sine) });
        }

        // Stop endpoints are scalars even on a parameter box. A varying
        // endpoint carries a full bound. Subtract in the endpoint domain.
        pub fn lerp(a: anytype, b: @TypeOf(a), u: T) !T {
            const d = try Transform(@TypeOf(a)).sub(b, a);
            return add(lift(a), try mul(d, u));
        }

        pub fn interpolate(left: anytype, right: @TypeOf(left), t: T) !Triple {
            var out: Triple = undefined;
            for (&out, left, right) |*x, a, b| x.* = try lerp(a, b, t);
            return out;
        }

        pub inline fn mixLab(first: Triple, last: Triple, t: T) !Triple {
            return fromLab(try interpolate(first, last, t));
        }

        fn weight(hue: f64, channel: usize) f64 {
            const h = @mod(hue, 2 * std.math.pi) * (3.0 / std.math.pi);
            const d = @abs(h - 2 * @as(f64, @floatFromInt(channel)));
            return std.math.clamp(2 - @min(d, 6 - d), 0, 1);
        }

        fn wave(hue: T, channel: usize) T {
            if (T == f64) return weight(hue, channel);
            const w = weight(hue.range.lo, channel);
            if (hue.isPoint()) return .interval(.point(w), hue.estimated);
            // The periodic triangular wave is 3/pi-Lipschitz, including
            // across wraparound. A varying floating modulo is estimated.
            const d = (hue.range.hi - hue.range.lo) * (3.0 / std.math.pi) + 16 * std.math.floatEps(f64);
            return .interval(.{ .lo = @max(0, w - d), .hi = @min(1, w + d) }, true);
        }

        fn radiusFactor(c: T) !T {
            if (T == f64) return @min(c, 1 - c);
            if (c.range.hi <= 0.5) return c;
            if (c.range.lo >= 0.5) return sub(lift(1), c);
            return .interval(.{ .lo = @min(c.range.lo, 1 - c.range.hi), .hi = 0.5 }, c.estimated);
        }

        pub fn cylindrical(comptime model: Color.Model, hue: T, saturation: T, component: T) !Triple {
            const low, const high = switch (model) {
                .hsl => blk: {
                    const radius = try mul(saturation, try radiusFactor(component));
                    break :blk .{ try sub(component, radius), try add(component, radius) };
                },
                .hsv => .{ try mul(component, try sub(lift(1), saturation)), component },
                else => @compileError("expected a cylindrical RGB model"),
            };
            var out: Triple = undefined;
            inline for (&out, 0..) |*x, i| x.* = try lerp(low, high, wave(hue, i));
            return out;
        }
    };
}
