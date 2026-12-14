//! Straight-alpha sRGB. Conversion to another space is local to an operation.
const std = @import("std");
const Color = @This();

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

fn unit(x: f64) bool {
    return x >= 0 and x <= 1;
}

pub fn valid(self: Color) bool {
    return unit(self.r) and unit(self.g) and unit(self.b) and unit(self.a);
}

pub fn maxDiff(self: Color, other: Color) f64 {
    return @max(@max(@abs(self.r - other.r), @abs(self.g - other.g)), @max(@abs(self.b - other.b), @abs(self.a - other.a)));
}

pub fn lerp(self: Color, other: Color, t: f64) Color {
    return .{
        .r = self.r + (other.r - self.r) * t,
        .g = self.g + (other.g - self.g) * t,
        .b = self.b + (other.b - self.b) * t,
        .a = self.a + (other.a - self.a) * t,
    };
}

pub fn mix(self: Color, other: Color, t: f64, space: Space) Color {
    if (t == 0) return self;
    if (t == 1) return other;
    if (space == .rgb) return self.lerp(other, t);
    const first = self.toLab();
    const last = other.toLab();
    return fromLab(first + (last - first) * @as(Triple, @splat(t)), self.a + (other.a - self.a) * t);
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

/// HSL and HSV share the same triangular channel waves between low and high.
pub fn cylindrical(model: enum { hsl, hsv }, hue: f64, saturation: f64, component: f64, alpha: f64) error{InvalidColor}!Color {
    if (!unit(saturation) or !unit(component) or !std.math.isFinite(hue)) return error.InvalidColor;
    const h = @mod(hue, 2 * std.math.pi) * (3.0 / std.math.pi);
    const radius = saturation * @min(component, 1 - component);
    const low = if (model == .hsl) component - radius else component * (1 - saturation);
    const high = if (model == .hsl) component + radius else component;
    var result: Color = .{ .a = alpha };
    inline for (.{ "r", "g", "b" }, 0..) |channel, i| {
        const d = @abs(h - 2 * @as(f64, i));
        const weight = std.math.clamp(2 - @min(d, 6 - d), 0, 1);
        @field(result, channel) = low + (high - low) * weight;
    }
    return result;
}

pub fn oklab(lightness: f64, a: f64, b: f64, alpha: f64) error{InvalidColor}!Color {
    if (!unit(lightness)) return error.InvalidColor;
    return fromLab(.{ lightness, a, b }, alpha);
}

pub fn oklch(lightness: f64, chroma: f64, hue: f64, alpha: f64) error{InvalidColor}!Color {
    if (!(chroma >= 0)) return error.InvalidColor;
    return oklab(lightness, chroma * @cos(hue), chroma * @sin(hue), alpha);
}

// Björn Ottosson's D65 linear-sRGB ↔ Oklab matrices (2021 revision).
// https://bottosson.github.io/posts/oklab/
const Triple = @Vector(3, f64);

fn linear(channel: f64) f64 {
    if (channel <= 0.04045) return channel / 12.92;
    return std.math.pow(f64, (channel + 0.055) / 1.055, 2.4);
}

fn encoded(channel: f64) f64 {
    // Clip to the output gamut only after the inverse transform.
    if (!std.math.isFinite(channel)) return std.math.nan(f64);
    if (channel <= 0.0031308) return @max(0, channel * 12.92);
    if (channel >= 1) return 1;
    return 1.055 * std.math.pow(f64, channel, 1.0 / 2.4) - 0.055;
}

fn toLab(self: Color) Triple {
    const r = linear(self.r);
    const g = linear(self.g);
    const b = linear(self.b);
    const l = std.math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
    const m = std.math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
    const s = std.math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
    return .{
        0.2104542553 * l + 0.7936177850 * m - 0.0040720468 * s,
        1.9779984951 * l - 2.4285922050 * m + 0.4505937099 * s,
        0.0259040371 * l + 0.7827717662 * m - 0.8086757660 * s,
    };
}

fn fromLab(lab: Triple, alpha: f64) Color {
    const lightness, const a, const b = lab;
    const roots: Triple = .{
        lightness + 0.3963377774 * a + 0.2158037573 * b,
        lightness - 0.1055613458 * a - 0.0638541728 * b,
        lightness - 0.0894841775 * a - 1.2914855480 * b,
    };
    const l, const m, const s = roots * roots * roots;
    return .{
        .r = encoded(4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s),
        .g = encoded(-1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s),
        .b = encoded(-0.0041960863 * l - 0.7034186147 * m + 1.7076147010 * s),
        .a = alpha,
    };
}

test "primary colors, wrapped hues and straight alpha" {
    const t = std.testing;
    const red = try hex("#f008");
    try t.expectEqual(red, try hex("FF000088"));
    try t.expectEqual(red, try cylindrical(.hsl, 2 * std.math.pi, 1, 0.5, red.a));
    try t.expect((try cylindrical(.hsv, -2 * std.math.pi / 3.0, 1, 1, 1)).maxDiff(try hex("00f")) < 1e-14);
    try t.expectError(error.InvalidColor, hex("#00122"));
    try t.expectError(error.InvalidColor, hex("#00Z"));
    try t.expectError(error.InvalidColor, cylindrical(.hsl, 0, 1.1, 0, 1));
    try t.expectError(error.InvalidColor, oklch(0.6, -0.1, 0, 1));
}

test "Oklab reference primaries, neutral midpoint and round trip" {
    const t = std.testing;
    const red = try hex("f00");
    try t.expect((try oklab(0.62795536, 0.22486306, 0.12584630, 1)).maxDiff(red) < 1e-6);
    try t.expect((try oklch(0.62795536, 0.25768331, 29.233885 * std.math.pi / 180.0, 1)).maxDiff(red) < 1e-6);
    const ink = try hex("#257fce44");
    try t.expect(fromLab(ink.toLab(), ink.a).maxDiff(ink) < 1e-6);
    try t.expectApproxEqAbs(@as(f64, 0.388573), black.mix(white, 0.5, .oklab).r, 1e-6);
    try t.expectEqual(@as(f64, 0.5), black.mix(white, 0.5, .rgb).r);
}
