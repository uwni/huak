//! Run from packages/plot: zig run -OReleaseSafe tests/acceptance.zig -- HUAK LIBTYPST
const std = @import("std");
const invalid = @import("acceptance/invalid.zig");
const gradients = @import("acceptance/gradients.zig");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.ExpectedHuakAndLibrary;
    const check: Check = .{ .a = a, .io = init.io, .binary = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[1], a), .library = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[2], a) };
    try std.Io.Dir.cwd().createDirPath(init.io, "target/acceptance");
    for ([_][]const u8{ "core", "statistics", "layout", "curves", "sankey", "legend" }) |name| {
        const output = try check.huak(&.{ "run", try check.fmt("tests/{s}.huak", .{name}) }, true);
        try contains(output, "checks passed");
    }
    const examples = [_][]const u8{ "basic", "axes", "statistical", "bar_labels", "dumbbell", "heatmap", "markers", "composition", "four_sides", "broken_axes", "functions", "stock", "sankey" };
    for (examples) |name| {
        const source = try check.fmt("examples/{s}.huak", .{name});
        _ = try check.huak(&.{ "check", source }, true);
        for ([_][]const u8{ "1", "4" }) |jobs| {
            _ = try check.huak(&.{ "run", source, "--jobs", jobs, try check.fmt("--output=target/acceptance/{s}-{s}.svg", .{ name, jobs }), try check.fmt("--output=target/acceptance/{s}-{s}.pdf", .{ name, jobs }) }, true);
        }
        for ([_][]const u8{ "svg", "pdf" }) |format| {
            const first = try check.read(try check.fmt("target/acceptance/{s}-1.{s}", .{ name, format }));
            const second = try check.read(try check.fmt("target/acceptance/{s}-4.{s}", .{ name, format }));
            if (!std.mem.eql(u8, first, second)) return error.ParallelOutputChanged;
            try contains(first, if (std.mem.eql(u8, format, "svg")) "<svg" else "%PDF-");
        }
        _ = try check.process(&.{ "rsvg-convert", "-o", try check.fmt("target/acceptance/{s}.png", .{name}), try check.fmt("target/acceptance/{s}-1.svg", .{name}) }, true);
        const text = try check.process(&.{ "pdftotext", try check.fmt("target/acceptance/{s}-1.pdf", .{name}), "-" }, true);
        if (text.len < 10) return error.MissingPdfText;
        if (std.mem.eql(u8, name, "four_sides")) {
            for ([_][]const u8{ "Frequency band", "Frequency (Hz)", "Gain (dB)", "Phase (degrees)" }) |label| try contains(text, label);
        }
        if (std.mem.eql(u8, name, "sankey")) {
            for ([_][]const u8{ "Solar", "Wind", "Gas", "Grid", "Heat", "Industry", "Homes", "Transit", "Losses" }) |label| {
                if (std.mem.count(u8, text, label) != 1) return error.WrongSankeyLabel;
            }
        }
        if (std.mem.eql(u8, name, "bar_labels")) {
            for ([_][]const u8{ "42", "1.2×", "+14%", "−5%", "58" }) |label| try contains(text, label);
        }
        if (std.mem.eql(u8, name, "dumbbell")) {
            for ([_][]const u8{ "Low", "High", "Threshold" }) |label| {
                if (std.mem.count(u8, text, label) != 1) return error.WrongDumbbellLegend;
            }
        }
    }
    try verifyBarLabels(check);
    try verifyDumbbell(check);
    try contains(try check.huak(&.{ "run", "tests/marker_gap.huak", "--output=target/acceptance/marker-gap.pdf", "--output=dashed=target/acceptance/marker-dashes.svg" }, true), "plot marker gap checks passed");
    const dashed = try check.read("target/acceptance/marker-dashes.svg");
    // Two continuous dashed strokes, clipped once each for the data and
    // legend sample, plus the plot area's own rectangular clip.
    if (std.mem.count(u8, dashed, "stroke-dasharray=\"7 1\"") != 2 or std.mem.count(u8, dashed, "<clipPath") != 3) return error.WrongDashedMarkerGap;
    _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", "target/acceptance/marker-gap.pdf", "target/acceptance/marker-gap" }, true);
    try verifyMarkerGap(try check.read("target/acceptance/marker-gap.ppm"));
    _ = try check.huak(&.{ "run", "tests/layout.huak", "--output=first=target/acceptance/first.svg", "--output=second=target/acceptance/second.svg" }, true);
    if (!std.mem.eql(u8, try check.read("target/acceptance/first.svg"), try check.read("target/acceptance/second.svg"))) return error.RepeatedRenderChanged;
    const Probe = enum { linear, logarithmic, crossing, fade, ramp };
    const probes = std.enums.values(Probe);
    var cmd: [2 + probes.len][]const u8 = undefined;
    cmd[0] = "run";
    cmd[1] = "tests/render_contracts.huak";
    inline for (probes, 2..) |probe, i| {
        cmd[i] = "--output=" ++ @tagName(probe) ++ "=target/acceptance/probe-" ++ @tagName(probe) ++ ".pdf";
    }
    _ = try check.huak(&cmd, true);
    for (probes) |probe| {
        const base = try check.fmt("target/acceptance/probe-{s}", .{@tagName(probe)});
        _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", try check.fmt("{s}.pdf", .{base}), base }, true);
        const ppm = try check.read(try check.fmt("{s}.ppm", .{base}));
        switch (probe) {
            .linear, .logarithmic => try verifyPixels(ppm),
            .crossing => try verifyCrossingBand(ppm),
            .fade => try gradients.fade(try probePixels(ppm)),
            .ramp => try gradients.ramp(try probePixels(ppm)),
        }
    }
    try contains(try check.huak(&.{ "run", "tests/rulers.huak", "--output=target/acceptance/rulers.pdf" }, true), "ruler checks passed");
    _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", "target/acceptance/rulers.pdf", "target/acceptance/rulers" }, true);
    try verifyRulers(try check.read("target/acceptance/rulers.ppm"));
    try contains(try check.huak(&.{ "run", "tests/breaks.huak", "--output=target/acceptance/breaks.pdf", "--output=segmented=target/acceptance/segmented.svg" }, true), "break checks passed");
    const segmented = try check.read("target/acceptance/segmented.svg");
    if (std.mem.find(u8, segmented, "<clipPath") != null) return error.DecorationsUseClip;
    // The inner shaft and both slashes use the native pen. The outer shaft and
    // its arrowhead are one filled path, the pen's dashes in place.
    for ([_][]const u8{ "stroke-dasharray=\"6 3\"", "stroke-dashoffset=\"1\"" }) |style| {
        if (std.mem.count(u8, segmented, style) != 3) return error.WrongBrokenSpinePen;
    }
    if (std.mem.count(u8, segmented, "fill=\"#000000\" fill-rule=\"nonzero\"") != 1) return error.WrongBrokenSpineArrow;
    _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", "target/acceptance/breaks.pdf", "target/acceptance/breaks" }, true);
    try verifyBreaks(try check.read("target/acceptance/breaks.ppm"));
    try contains(try check.huak(&.{ "run", "tests/options.huak", "--output=legend_sample=target/acceptance/legend-sample.svg", "--output=legend_bare=target/acceptance/legend-bare.svg" }, true), "plot option checks passed");
    // legend_line=false removes exactly the legend sample: one line for the
    // red series and the three errorbar strokes for the blue one.
    const legend_sample = try check.read("target/acceptance/legend-sample.svg");
    const legend_bare = try check.read("target/acceptance/legend-bare.svg");
    for ([_]struct { stroke: []const u8, sample: usize }{ .{ .stroke = "stroke=\"#ff0000\"", .sample = 1 }, .{ .stroke = "stroke=\"#0000ff\"", .sample = 3 } }) |series| {
        if (std.mem.count(u8, legend_sample, series.stroke) != std.mem.count(u8, legend_bare, series.stroke) + series.sample) return error.WrongLegendSample;
    }
    for (invalid.cases, 0..) |case, i| {
        const path = try check.fmt("target/acceptance/invalid-{d}.huak", .{i});
        try std.Io.Dir.cwd().writeFile(init.io, .{ .sub_path = path, .data = try check.fmt("import \"../../plot.huak\".*\nf:=Figure(400pt,300pt)\n{s}\n", .{case.source}) });
        try contains(try check.huak(&.{ "run", path }, false), case.expected);
    }
    std.debug.print("Plot acceptance passed: 12 numerical/DSL suites, {d} galleries, {d} SVG/PDF gallery exports, repeated/parallel equality, native PDF text, clipping/marker/marker-gap/dumbbell/axis/arrow/break/crossing-band/gradient raster contracts, {d} negative cases.\n", .{ examples.len, examples.len * 4, invalid.cases.len });
}

fn verifyDumbbell(check: Check) !void {
    const log = try check.huak(&.{ "run", "tests/dumbbell.huak", "--output=target/acceptance/dumbbell.pdf", "--output=key=target/acceptance/dumbbell-key.svg" }, true);
    try contains(log, "plot dumbbell checks passed");
    const key = try check.read("target/acceptance/dumbbell-key.svg");
    // One nonzero shaft in the data and one in the combined legend sample.
    if (std.mem.count(u8, key, "stroke-dasharray=\"3 2\"") != 2) return error.WrongDumbbellStroke;
    _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", "target/acceptance/dumbbell.pdf", "target/acceptance/dumbbell" }, true);
    const pixels = try probePixels(try check.read("target/acceptance/dumbbell.ppm"));
    // Centers are at x = 48.4 and 154.6. In row one the gaps reveal a
    // green guide. Row two swaps the symbols and has a white background.
    const red = [3]u8{ 255, 0, 0 };
    const blue = [3]u8{ 0, 0, 255 };
    const green = [3]u8{ 0, 255, 0 };
    const white = [3]u8{ 255, 255, 255 };
    const black = [3]u8{ 0, 0, 0 };
    for ([_]usize{ 54, 98, 143 }, [_][5][3]u8{
        .{ blue, green, black, green, red },
        .{ red, white, black, white, blue },
        .{ white, white, white, white, white },
    }, [_][5]usize{
        .{ 48, 52, 101, 147, 154 },
        .{ 48, 55, 101, 150, 154 },
        .{ 48, 55, 101, 150, 154 },
    }) |y, colors, columns| {
        for (colors, columns) |color, x| {
            if (!std.mem.eql(u8, pixels[(y * 200 + x) * 3 ..][0..3], &color)) return error.WrongDumbbellPixels;
        }
    }
}

fn verifyBarLabels(check: Check) !void {
    const log = try check.huak(&.{
        "run",
        "tests/bar_labels.huak",
        "--output=tracked=target/acceptance/bar-tracked.pdf",
        "--output=proof_labels=target/acceptance/bar-proof.pdf",
        "--output=proof_labels=target/acceptance/bar-proof.svg",
    }, true);
    try contains(log, "plot bar label checks passed");
    const tracked = try check.process(&.{ "pdftotext", "target/acceptance/bar-tracked.pdf", "-" }, true);
    for ([_][]const u8{ "row0", "row2" }) |label| {
        if (std.mem.count(u8, tracked, label) != 1) return error.WrongStackedLabel;
    }
    if (std.mem.count(u8, tracked, "row") != 2) return error.UnexpectedBarLabel;
    const proof = try check.process(&.{ "pdftotext", "target/acceptance/bar-proof.pdf", "-" }, true);
    for ([_][]const u8{ "S315", "S#literal", "Slast", "Series" }) |label| {
        if (std.mem.count(u8, proof, label) != 1) return error.WrongBarLabel;
    }
    for ([_][]const u8{ "missing", "omitted" }) |label| {
        if (std.mem.find(u8, proof, label) != null) return error.UnexpectedBarLabel;
    }
    try contains(try check.read("target/acceptance/bar-proof.svg"), "fill=\"#ff0000\"");
}

const Check = struct {
    a: std.mem.Allocator,
    io: std.Io,
    binary: []const u8,
    library: []const u8,
    fn fmt(self: Check, comptime pattern: []const u8, args: anytype) ![]const u8 {
        return self.a.print(pattern, args);
    }
    fn read(self: Check, path: []const u8) ![]const u8 {
        return std.Io.Dir.cwd().readFileAlloc(self.io, path, self.a, .limited(64 * 1024 * 1024));
    }
    fn process(self: Check, argv: []const []const u8, success: bool) ![]const u8 {
        const result = try std.process.run(self.a, self.io, .{ .argv = argv, .stdout_limit = .limited(1024 * 1024), .stderr_limit = .limited(1024 * 1024) });
        if (result.term != .exited or (result.term.exited == 0) != success) {
            std.debug.print("{any}\n{s}\n{s}\n", .{ argv, result.stdout, result.stderr });
            return error.UnexpectedProcessResult;
        }
        return if (success) result.stdout else result.stderr;
    }
    fn huak(self: Check, args: []const []const u8, success: bool) ![]const u8 {
        const argv = try self.a.alloc([]const u8, args.len + 3);
        argv[0] = self.binary;
        @memcpy(argv[1 .. args.len + 1], args);
        argv[args.len + 1] = "--libtypst";
        argv[args.len + 2] = self.library;
        return self.process(argv, success);
    }
};
fn contains(bytes: []const u8, expected: []const u8) !void {
    if (std.mem.find(u8, bytes, expected) == null) {
        std.debug.print("Expected {s}:\n{s}\n", .{ expected, bytes });
        return error.MissingExpectedText;
    }
}

// Poppler at 72 dpi gives one pixel per physical point. These expectations
// are independent of SVG markup: no data may escape x = 13..190, and the
// 12 pt blue square must retain the same physical footprint on both scales.
fn verifyPixels(ppm: []const u8) !void {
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

fn verifyRulers(ppm: []const u8) !void {
    const pixels = try probePixels(ppm);
    var marker: usize = 0;
    var data_head: usize = 0;
    var reversed_head: usize = 0;
    var line_heads = [2]usize{ 0, 0 };
    for (0..200) |y| for (0..200) |x| {
        const p = pixels[(y * 200 + x) * 3 ..][0..3];
        if (p[0] > 240 and p[1] < 30 and p[2] < 30) {
            // log10(10) is halfway across. Reversed 50/200 is 3/4 up.
            if (x < 95 or x > 104 or y < 51 or y > 61) return error.LayerUsesWrongRuler;
            marker += 1;
        }
        if (p[1] > 100 and p[0] < 100 and p[2] < 100 and (y < 98 or y > 101)) {
            if (x < 147 or x > 159) return error.DataArrowPointsBackward;
            data_head += 1;
        }
        if (p[2] > 200 and p[0] < 100 and p[1] < 100 and (x < 185 or x > 188)) {
            if (y < 173 or y > 185) return error.AxisArrowPointsBackward;
            reversed_head += 1;
        }
        if (p[0] > 200 and p[2] > 200 and p[1] < 100) {
            if (x > 58 and x < 115) return error.LineCrossesMissingSample;
            if (y < 142 or y > 145) {
                if (x > 44 and x < 56) line_heads[0] += 1 else if (x > 140 and x < 152) line_heads[1] += 1 else return error.MisplacedLineArrow;
            }
        }
    };
    if (marker < 45 or data_head < 6 or reversed_head < 6 or line_heads[0] < 4 or line_heads[1] < 4) return error.MissingRulerGeometry;
}

fn probePixels(ppm: []const u8) ![]const u8 {
    const header = "P6\n200 200\n255\n";
    if (!std.mem.startsWith(u8, ppm, header) or ppm.len != header.len + 200 * 200 * 3) return error.UnexpectedRaster;
    return ppm[header.len..];
}

fn verifyMarkerGap(ppm: []const u8) !void {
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
fn verifyCrossingBand(ppm: []const u8) !void {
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

fn verifyBreaks(ppm: []const u8) !void {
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
