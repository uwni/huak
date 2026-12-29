// Pixel centers at 72 dpi. The panel covers x = 13..190, y = 10..187.
const std = @import("std");

fn sample(pixels: []const u8, x: usize, y: usize, expected: [3]u8) !void {
    const actual = pixels[(y * 200 + x) * 3 ..][0..3];
    for (actual, expected) |got, want| {
        if (@max(got, want) - @min(got, want) > 5) {
            std.debug.print("Gradient at ({d}, {d}): expected {any}, got {any}\n", .{ x, y, expected, actual });
            return error.WrongGradient;
        }
    }
}

fn redBlue(t: f64) [3]u8 {
    const b: u8 = @intFromFloat(@round(t * 255));
    return .{ 255 - b, 0, b };
}

pub fn source(pixels: []const u8) !void {
    // Invert the reversed log axis at pixel centers, independently of
    // the adaptive path. The parametric line has x(t) = t^2.
    for ([_]usize{ 29, 56, 86, 126, 163 }) |col| {
        const u = (190 - (@as(f64, @floatFromInt(col)) + 0.5)) / 177;
        const x = std.math.pow(f64, 100, u);
        const curve: usize = @intFromFloat(187 - 177 * (0.15 + 0.16 * u));
        try sample(pixels, col, curve, redBlue(x / 128));
        try sample(pixels, col, if (x < 10) 54 else 27, redBlue(x / 128));
        try sample(pixels, col, 89, redBlue((@sqrt(x) - 1) / 9));
    }
}

pub fn polarSource(pixels: []const u8) !void {
    // At the top spoke theta = 1.5, so t = 4 ± sqrt(2.5) and r = 90t/8.
    for ([_]f64{ 4 - @sqrt(2.5), 4 + @sqrt(2.5) }) |t| {
        try sample(pixels, 100, @intFromFloat(100 - 90 * t / 8), redBlue((t - 1) / 6));
    }
    // Angles 7.5 units above the lower limit would wrap onto this spoke.
    for ([_]usize{ 22, 50, 88 }) |row| try sample(pixels, 100, row, .{ 255, 255, 255 });
}

pub fn fade(pixels: []const u8) !void {
    // Blue over red. Opacity reaches 50% at a quarter of the panel height
    // and 2/3 halfway up, independently of the height of either run.
    for ([_]usize{ 33, 149 }) |x| {
        try sample(pixels, x, 143, .{ 128, 0, 127 });
        try sample(pixels, x, 99, .{ 85, 0, 170 });
    }
    try sample(pixels, 100, 99, .{ 255, 0, 0 });
    try sample(pixels, 149, 24, .{ 13, 0, 242 });
    // The swatch spans the full ramp in its own 6 pt frame, aligned
    // to the measured key 5 pt inside the panel's upper-left corner.
    try sample(pixels, 28, 17, .{ 37, 0, 218 });
    try sample(pixels, 28, 20, .{ 122, 0, 133 });
}

pub fn ramp(pixels: []const u8) !void {
    // Quarter and three-quarter colors, with white in the break and
    // outside the two band boundaries.
    try sample(pixels, 22, 100, .{ 255, 255, 255 }); // excluded by where
    try sample(pixels, 57, 100, .{ 191, 0, 64 });
    try sample(pixels, 146, 100, .{ 64, 0, 191 });
    try sample(pixels, 100, 100, .{ 255, 255, 255 });
    try sample(pixels, 57, 30, .{ 255, 255, 255 });
    try sample(pixels, 146, 170, .{ 255, 255, 255 });
}
