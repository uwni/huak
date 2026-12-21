//! Straight-alpha sRGB. Conversion to another space is local to an operation.
const std = @import("std");
const Color = @This();
const transform = @import("space.zig");
const math = @import("color_math.zig");
const Point = math.Operations(f64);

pub const Model = enum {
    rgb,
    hsl,
    hsv,
    oklab,
    oklch,

    pub fn isHue(model: Model, channel: usize) bool {
        return switch (model) {
            .hsl, .hsv => channel == 0,
            .oklch => channel == 2,
            else => false,
        };
    }
};

/// The same four channels over a parameter interval or rectangle.
/// The caller owns the scalar bounds, including their Bernstein models.
pub fn Bounds(comptime dim: usize) type {
    return math.Operations(@import("../expr/scalar_bound.zig").Bound(dim));
}

r: f64 = 0,
g: f64 = 0,
b: f64 = 0,
a: f64 = 1,

pub const black: Color = .{};
pub const white: Color = .{ .r = 1, .g = 1, .b = 1 };
pub const max_level = 255;
/// Half a step of the 8-bit channels outputs write.
pub const tolerance = 0.5 / @as(f64, max_level);
pub const Space = enum { rgb, oklab };

pub fn level(channel: f64) f64 {
    return @round(channel * max_level);
}

pub fn valid(self: Color) bool {
    for (self.values()) |x| Point.unit(&x) catch return false;
    return true;
}

pub fn maxDiff(self: Color, other: Color) f64 {
    return @max(@max(@abs(self.r - other.r), @abs(self.g - other.g)), @max(@abs(self.b - other.b), @abs(self.a - other.a)));
}

pub fn values(self: Color) [4]f64 {
    return .{ self.r, self.g, self.b, self.a };
}

fn fromValues(v: [4]f64) Color {
    return .{ .r = v[0], .g = v[1], .b = v[2], .a = v[3] };
}

/// Model components followed by straight alpha. Hue is in radians.
pub fn make(model: Model, inputs: [4]f64) error{InvalidColor}!Color {
    return fromValues(try Point.make(model, inputs));
}

/// Evaluate the chord itself, including its original floating operation order.
pub fn lerp(self: Color, other: Color, t: f64) Color {
    var result: [4]f64 = undefined;
    for (&result, self.values(), other.values()) |*x, a, b| x.* = transform.Point.lerp(a, b, t) catch unreachable;
    return fromValues(result);
}

/// Straight RGBA over the unit square. Corner order is 00, 01, 11, 10,
/// as in the tensor Bernstein net.
pub fn bilinear(corners: [4]Color, u: f64, v: f64) Color {
    const interpolate = @import("../algebra.zig").bernstein.bilinear;
    var result: Color = undefined;
    inline for (.{ "r", "g", "b", "a" }) |channel| {
        @field(result, channel) = interpolate(.{ @field(corners[0], channel), @field(corners[1], channel), @field(corners[2], channel), @field(corners[3], channel) }, u, v);
    }
    return result;
}

/// Restriction to a rectangle in the same unit square.
pub fn bilinearCorners(corners: [4]Color, u: [2]f64, v: [2]f64) [4]Color {
    return .{
        bilinear(corners, u[0], v[0]),
        bilinear(corners, u[0], v[1]),
        bilinear(corners, u[1], v[1]),
        bilinear(corners, u[1], v[0]),
    };
}

/// Mix two valid colors at a finite weight in [0, 1]. Exact endpoints
/// bypass the color space round trip, including for transparent colors.
pub fn mix(self: Color, other: Color, t: f64, space: Space) error{InvalidColor}!Color {
    return fromValues(try Point.mix(self.values(), other.values(), t, space));
}

pub fn hex(text: []const u8) error{InvalidColor}!Color {
    const digits = if (std.mem.startsWith(u8, text, "#")) text[1..] else text;
    var bytes = [_]u8{ 0, 0, 0, 255 };
    switch (digits.len) {
        3, 4 => for (digits, 0..) |ch, i| {
            bytes[i] = (std.fmt.charToDigit(ch, 16) catch return error.InvalidColor) * 17;
        },
        6, 8 => _ = std.fmt.hexToBytes(&bytes, digits) catch return error.InvalidColor,
        else => return error.InvalidColor,
    }
    return .{
        .r = @as(f64, @floatFromInt(bytes[0])) / max_level,
        .g = @as(f64, @floatFromInt(bytes[1])) / max_level,
        .b = @as(f64, @floatFromInt(bytes[2])) / max_level,
        .a = @as(f64, @floatFromInt(bytes[3])) / max_level,
    };
}

test "primary colors, wrapped hues and straight alpha" {
    const t = std.testing;
    const red = try hex("#f008");
    try t.expectEqual(red, try hex("FF000088"));
    try t.expectEqual(red, try make(.hsl, .{ 2 * std.math.pi, 1, 0.5, red.a }));
    try t.expect((try make(.hsv, .{ -2 * std.math.pi / 3.0, 1, 1, 1 })).maxDiff(try hex("00f")) < 1e-14);
    try t.expectError(error.InvalidColor, hex("#00122"));
    try t.expectError(error.InvalidColor, hex("#00Z"));
    try t.expectError(error.InvalidColor, make(.hsl, .{ 0, 1.1, 0, 1 }));
    try t.expectError(error.InvalidColor, make(.oklch, .{ 0.6, -0.1, 0, 1 }));
}

test "Oklab reference primaries, neutral midpoint and round trip" {
    const t = std.testing;
    const red = try hex("f00");
    try t.expect((try make(.oklab, .{ 0.62795536, 0.22486306, 0.12584630, 1 })).maxDiff(red) < 1e-6);
    try t.expect((try make(.oklch, .{ 0.62795536, 0.25768331, 29.233885 * std.math.pi / 180.0, 1 })).maxDiff(red) < 1e-6);
    const ink = try hex("#257fce44");
    const l, const a, const b = transform.labComponents(ink);
    try t.expect((try make(.oklab, .{ l, a, b, ink.a })).maxDiff(ink) < 1e-6);
    try t.expectApproxEqAbs(@as(f64, 0.388573), (try black.mix(white, 0.5, .oklab)).r, 1e-6);
    try t.expectEqual(@as(f64, 0.5), (try black.mix(white, 0.5, .rgb)).r);
}
