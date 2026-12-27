//! Pixel checks for Plot PDF fixtures rendered at 72 dpi.
const std = @import("std");

pub fn verifyTerminalTicks(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    // All edges fall on integral points. Check the entire stroke footprint,
    // including the outer 3 x 3 corners and the overlap at each T junction.
    for (0..200) |y| for (0..200) |x| {
        const shaft = (y >= 47 and y < 53) or (y >= 97 and y < 103) or (y >= 147 and y < 153);
        const tick = (y >= 50 and y < 60) or (y >= 90 and y < 100) or (y >= 140 and y < 160);
        const ink = x >= 7 and x < 193 and (shaft or ((x < 13 or x >= 187) and tick));
        const p = pixels[(y * 200 + x) * 3 ..][0..3];
        // Poppler can round a partially covered boundary by two levels.
        const want: u8 = if (ink) 127 else 255;
        if (p[0] != 255 or p[1] != p[2] or @max(p[1], want) - @min(p[1], want) > 2) {
            std.debug.print("Terminal tick at ({d},{d}): {any}, expected green = {d}\n", .{ x, y, p.*, want });
            return error.WrongTerminalTickCoverage;
        }
    };
}

pub fn verifySharedGrid(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    var blue: usize = 0;
    var white: usize = 0;
    for (0..200) |y| {
        const point = pixels[(y * 200 + 100) * 3 ..][0..3];
        const expected: [3]u8 = if (y < 10 or y >= 190)
            .{ 255, 255, 255 }
        else if (y >= 43 and y < 47)
            .{ 0, 0, 255 }
        else
            .{ 255, 0, 0 };
        if (!std.mem.eql(u8, point, &expected)) return error.WrongGridSpanOrOrder;
        const front = pixels[(y * 200 + 55) * 3 ..][0..3];
        if (y >= 10 and y < 190 and !std.mem.eql(u8, front, &.{ 255, 0, 0 })) return error.MissingForegroundGrid;
        // x = 1 projects to 10 + 180 * 11/20 = 109. The upper axis's
        // dashes must reveal the paper. The gutter and lower grid stay red.
        const axis = pixels[(y * 200 + 109) * 3 ..][0..3];
        if (y >= 10 and y < 80) {
            if (std.mem.eql(u8, axis, &.{ 0, 0, 255 })) {
                blue += 1;
            } else if (std.mem.eql(u8, axis, &.{ 255, 255, 255 })) {
                white += 1;
            } else return error.GridBehindVisibleAxis;
        } else if (y >= 80 and y < 190 and !std.mem.eql(u8, axis, &.{ 255, 0, 0 })) return error.MissingGridExtension;
    }
    if (blue < 30 or white < 30) return error.MissingInteriorAxis;
}

// Poppler at 72 dpi gives one pixel per physical point. These expectations
// are independent of SVG markup: no data may escape x = 13..190, and the
// 12 pt blue square must retain the same physical footprint on both scales.
pub fn verifyPixels(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    var blue: usize = 0;
    var red: usize = 0;
    for (0..200) |y| for (0..200) |x| {
        const p = pixels[(y * 200 + x) * 3 ..][0..3];
        if (x < 12 or x > 190) {
            if (!std.mem.eql(u8, p, &.{ 255, 255, 255 })) return error.DataEscapedClip;
        }
        if (p[2] > 240 and p[0] < 20 and p[1] < 20) {
            if (x < 95 or x > 108 or y < 47 or y > 61) return error.MarkerMovedOrStretched;
            blue += 1;
        }
        if (p[0] > 240 and p[1] < 20 and p[2] < 20) red += 1;
    };
    if (blue < 110 or blue > 169 or red < 175) return error.MissingOrMisSizedGeometry;
}

pub fn verifyAxes(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    var marker: usize = 0;
    var data_head: usize = 0;
    var reversed_head: usize = 0;
    var line_heads = [2]usize{ 0, 0 };
    for (0..200) |y| for (0..200) |x| {
        const p = pixels[(y * 200 + x) * 3 ..][0..3];
        if (p[0] > 240 and p[1] < 30 and p[2] < 30) {
            // log10(10) is halfway across. Reversed 50/200 is 3/4 up.
            if (x < 95 or x > 104 or y < 50 or y > 59) return error.LayerUsesWrongScale;
            marker += 1;
        }
        if (p[1] > 100 and p[0] < 100 and p[2] < 100 and (y < 98 or y > 101)) {
            if (x < 150 or x > 162) return error.DataArrowPointsBackward;
            data_head += 1;
        }
        if (p[2] > 200 and p[0] < 100 and p[1] < 100 and (x < 188 or x > 191)) {
            if (y < 176 or y > 188) return error.AxisArrowPointsBackward;
            reversed_head += 1;
        }
        if (p[0] > 200 and p[2] > 200 and p[1] < 100) {
            if (x > 56 and x < 117) return error.LineCrossesMissingSample;
            if (y < 143 or y > 146) {
                if (x > 44 and x < 56) line_heads[0] += 1 else if (x > 143 and x < 155) line_heads[1] += 1 else return error.MisplacedLineArrow;
            }
        }
    };
    if (marker < 45 or data_head < 6 or reversed_head < 6 or line_heads[0] < 4 or line_heads[1] < 4) return error.MissingAxisGeometry;
}

pub fn probePixels(ppm: []const u8) ![]const u8 {
    const header = "P6\n200 200\n255\n";
    if (!std.mem.startsWith(u8, ppm, header) or ppm.len != header.len + 200 * 200 * 3) return error.UnexpectedRaster;
    return ppm[header.len..];
}

pub fn verifyLabelCuts(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    // At the centers of the three O's the paper, opaque band and translucent
    // band must match the undisturbed area just to the right and above.
    for ([_]usize{ 55, 100, 145 }, [_]u8{ 255, 0, 127 }) |x, rg| {
        const at = pixels[(100 * 200 + x) * 3 ..][0..3];
        const reference = pixels[(80 * 200 + x + 5) * 3 ..][0..3];
        if (!std.mem.eql(u8, at, reference) or at[0] != at[1] or at[2] != 255 or @max(at[0], rg) - @min(at[0], rg) > 1) return error.LabelChangedFill;
        if (!std.mem.eql(u8, pixels[(80 * 200 + x) * 3 ..][0..3], &.{ 0, 255, 0 })) return error.MissingGridOutsideLabel;
        if (!std.mem.eql(u8, pixels[(100 * 200 + x + 12) * 3 ..][0..3], &.{ 255, 0, 0 })) return error.MissingLineOutsideLabel;
    }
}

pub fn verifyMarkerGap(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    // The center is (101.5, 98.5). Sample away from antialiased boundaries.
    for (87..116) |x| {
        const distance = @max(x, 101) - @min(x, 101);
        if (distance == 6 or distance == 11) continue;
        const actual = pixels[(98 * 200 + x) * 3 ..][0..3];
        const expected: [3]u8 = if (distance < 6)
            .{ 0, 0, 255 } // marker
        else if (distance > 11)
            .{ 255, 0, 0 } // its line
        else if (x < 101)
            .{ 0, 255, 0 } // earlier layer
        else
            .{ 255, 204, 0 }; // page behind the figure
        if (!std.mem.eql(u8, actual, &expected)) return error.WrongMarkerGap;
    }
}

// Bounds crossing in the middle of the plot area make the band a bowtie
// that reaches all four sides. Over 4 pt sideways from its diagonals, the
// side triangles must be filled and the top and bottom ones left blank;
// taking the smaller and larger bound at each sample would fill them all.
pub fn verifyCrossingBand(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    var low = [2]usize{ 200, 200 };
    var high = [2]usize{ 0, 0 };
    for (0..200) |y| for (0..200) |x| {
        const p = pixels[(y * 200 + x) * 3 ..][0..3];
        if (p[2] > 240 and p[0] < 20 and p[1] < 20) {
            low = .{ @min(low[0], x), @min(low[1], y) };
            high = .{ @max(high[0], x), @max(high[1], y) };
        }
    };
    if (high[0] < low[0] + 170 or high[1] < low[1] + 170) return error.MissingCrossingBand;
    // Doubled pixel coordinates keep the centers integral.
    const center = [2]f64{ @floatFromInt(low[0] + high[0] + 1), @floatFromInt(low[1] + high[1] + 1) };
    const aspect = @as(f64, @floatFromInt(high[0] + 1 - low[0])) / @as(f64, @floatFromInt(high[1] + 1 - low[1]));
    for (low[1]..high[1] + 1) |y| for (low[0]..high[0] + 1) |x| {
        const p = pixels[(y * 200 + x) * 3 ..][0..3];
        const sideways = @abs(@as(f64, @floatFromInt(2 * x + 1)) - center[0]) - aspect * @abs(@as(f64, @floatFromInt(2 * y + 1)) - center[1]);
        if (sideways > 8 and !(p[2] > 240 and p[0] < 20 and p[1] < 20)) return error.CrossingBandUnfilled;
        if (sideways < -8 and !std.mem.eql(u8, p, &.{ 255, 255, 255 })) return error.CrossingBandOverfilled;
    };
}

pub fn verifyBreaks(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    var red: usize = 0;
    var green = [2]usize{ 0, 0 };
    for (0..200) |y| for (0..200) |x| {
        const p = pixels[(y * 200 + x) * 3 ..][0..3];
        // The data and grid leave the break transparent. Within 5 pt of a
        // spine the slashes themselves can cross into the gap.
        if ((x >= 94 and x <= 108 and (y < 182 or y > 192)) or
            (y >= 91 and y <= 105 and (x < 8 or x > 18)))
        {
            if (p[0] != 255 or p[1] != 204 or p[2] != 0) return error.BreakIsNotTransparent;
        }
        // Follow the black shafts along their full retained lengths, right
        // up to each slash. The middle of each break shows the orange page.
        if ((y == 187 and ((x >= 13 and x < 93) or (x >= 110 and x < 190))) or
            (x == 12 and ((y >= 10 and y < 90) or (y >= 107 and y < 187))))
        {
            if (!std.mem.eql(u8, p, &.{ 0, 0, 0 })) return error.SpineStopsBeforeBreakMark;
        }
        if ((y == 187 and x >= 95 and x <= 106) or (x == 12 and y >= 93 and y <= 103)) {
            if (!std.mem.eql(u8, p, &.{ 255, 204, 0 })) return error.SpineCrossesBreak;
        }
        if (p[0] > 220 and p[2] > 220 and p[1] < 40) return error.OmittedMarkerVisible;
        if (p[0] > 220 and p[1] < 40 and p[2] < 40) {
            if (x < 146 or x > 154 or y < 143 or y > 151) return error.WrongBrokenCoordinate;
            red += 1;
        }
        if (x >= 52 and x <= 54 and p[1] > 140 and p[0] < 50 and p[2] < 50) {
            if (y > 107) green[0] += 1 else if (y < 90) green[1] += 1;
        }
    };
    if (red < 25 or green[0] < 28 or green[1] < 28) return error.BrokenLayerMissing;
    // Crossings on each side follow the original slope, even though the two
    // data endpoints fall into different x and y intervals.
    for ([_][2]usize{ .{ 33, 131 }, .{ 170, 66 } }) |xy| {
        const p = pixels[(xy[1] * 200 + xy[0]) * 3 ..][0..3];
        if (p[0] < 160 or p[1] < 160 or p[2] < 160) return error.WrongBreakIntersection;
    }
}
