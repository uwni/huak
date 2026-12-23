//! Fixtures shared by the color patch tests.
const g = @import("../../geometry.zig");

pub fn plane(width: f64, height: f64) [16]g.Point {
    return @import("../../color_patches.zig").plane(.zero, .{ .x = width, .y = height });
}
