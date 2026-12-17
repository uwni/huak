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
