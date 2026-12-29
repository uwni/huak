//! Run from packages/plot: zig run -OReleaseSafe tests/acceptance.zig -- HUAK LIBTYPST
const std = @import("std");
const invalid = @import("acceptance/invalid.zig");
const gradients = @import("acceptance/gradients.zig");
const raster = @import("acceptance/raster.zig");

pub fn main(init: std.process.Init) !void {
    const a = init.arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 3) return error.ExpectedHuakAndLibrary;
    const check: Check = .{ .a = a, .io = init.io, .binary = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[1], a), .library = try std.Io.Dir.cwd().realPathFileAlloc(init.io, args[2], a) };
    try std.Io.Dir.cwd().createDirPath(init.io, "target/acceptance");
    try contains(try check.huak(&.{
        "run",                                            "tests/limits.huak",
        "--output=product=target/acceptance/product.svg", "--output=maximum_plot=target/acceptance/maximum.pdf",
        "--output=two_arcs=target/acceptance/arcs.svg",   "--output=tangent=target/acceptance/tangent.pdf",
        "--output=corners=target/acceptance/corners.svg", "--output=duplicate=target/acceptance/duplicate.pdf",
        "--output=bound=target/acceptance/bound.svg",
    }, true), "plot endpoint checks passed");
    const suites = [_][]const u8{ "core", "radial", "path_axis", "statistics", "layout", "shared_grid", "ticks", "curves", "piecewise", "domains", "sankey", "legend", "bar_entrance", "plot3d" };
    for (suites) |name| {
        const output = try check.huak(&.{ "run", try check.fmt("tests/{s}.huak", .{name}) }, true);
        try contains(output, "checks passed");
    }
    const examples = [_][]const u8{ "basic", "axes", "polar", "radar", "path_axis", "shared_grid", "interior_axes", "secondary_scale", "statistical", "bar_labels", "dumbbell", "heatmap", "heatmap3d", "bar3d", "surface3d", "fourier3d", "waterfall3d", "markers", "composition", "four_sides", "broken_axes", "functions", "chirplet", "waveforms", "domains", "stock", "sankey" };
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
    try verifyBarEntrance(check);
    try verifyDumbbell(check);
    try contains(try check.huak(&.{ "run", "tests/marker_gap.huak", "--output=target/acceptance/marker-gap.pdf", "--output=dashed=target/acceptance/marker-dashes.svg" }, true), "plot marker gap checks passed");
    const dashed = try check.read("target/acceptance/marker-dashes.svg");
    // Two continuous dashed strokes, clipped once each for the data and
    // legend sample, plus the plot area's own rectangular clip.
    if (std.mem.count(u8, dashed, "stroke-dasharray=\"7 1\"") != 2 or std.mem.count(u8, dashed, "<clipPath") != 3) return error.WrongDashedMarkerGap;
    _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", "target/acceptance/marker-gap.pdf", "target/acceptance/marker-gap" }, true);
    try raster.verifyMarkerGap(try check.read("target/acceptance/marker-gap.ppm"));
    try contains(try check.huak(&.{ "run", "tests/label_cuts.huak", "--output=target/acceptance/label-cuts.pdf" }, true), "plot label cut checks passed");
    _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", "target/acceptance/label-cuts.pdf", "target/acceptance/label-cuts" }, true);
    try raster.verifyLabelCuts(try check.read("target/acceptance/label-cuts.ppm"));
    _ = try check.huak(&.{ "run", "tests/layout.huak", "--output=first=target/acceptance/first.svg", "--output=second=target/acceptance/second.svg" }, true);
    if (!std.mem.eql(u8, try check.read("target/acceptance/first.svg"), try check.read("target/acceptance/second.svg"))) return error.RepeatedRenderChanged;
    const Probe = enum { linear, logarithmic, crossing, fade, ramp, source, polar_source, shared, joined };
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
            .linear, .logarithmic => try raster.verifyPixels(ppm),
            .crossing => try raster.verifyCrossingBand(ppm),
            .shared => try raster.verifySharedGrid(ppm),
            .joined => try raster.verifyTerminalTicks(ppm),
            .fade => try gradients.fade(try raster.probePixels(ppm)),
            .ramp => try gradients.ramp(try raster.probePixels(ppm)),
            .source => try gradients.source(try raster.probePixels(ppm)),
            .polar_source => try gradients.polarSource(try raster.probePixels(ppm)),
        }
    }
    try contains(try check.huak(&.{ "run", "tests/axes.huak", "--output=target/acceptance/axes.pdf" }, true), "axis checks passed");
    _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", "target/acceptance/axes.pdf", "target/acceptance/axes" }, true);
    try raster.verifyAxes(try check.read("target/acceptance/axes.ppm"));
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
    try raster.verifyBreaks(try check.read("target/acceptance/breaks.ppm"));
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
    std.debug.print("Plot acceptance passed: {d} numerical/DSL suites, {d} galleries, {d} SVG/PDF gallery exports, repeated/parallel equality, native PDF text, bar entrance animation, clipping/marker/marker-gap/label-cut/dumbbell/axis/shared-grid/arrow/break/crossing-band/gradient raster contracts, {d} negative cases.\n", .{ suites.len + 8, examples.len, examples.len * 4, invalid.cases.len });
}

fn verifyBarEntrance(check: Check) !void {
    _ = try check.huak(&.{ "run", "examples/bar_entrance.huak", "--output=chart=target/acceptance/growth.svg", "--output=final=target/acceptance/growth.pdf" }, true);
    const svg = try check.read("target/acceptance/growth.svg");
    // One scale track for all bar bodies, one fade for all labels.
    if (std.mem.count(u8, svg, "class=\"huak-a") != 2) return error.WrongBarAnimationTargets;
    try contains(svg, "transform:scale(1,0)");
    try contains(svg, "0.45s cubic-bezier(0,0,0.58,1)");
    try contains(svg, "80%{opacity:0}100%{opacity:1}");
    try contains(svg, "transform=\"scale(1 1)\" class=");
    try contains(svg, "opacity=\"1\" class=");
    try contains(try check.read("target/acceptance/growth.pdf"), "%PDF-");
}

fn verifyDumbbell(check: Check) !void {
    const log = try check.huak(&.{ "run", "tests/dumbbell.huak", "--output=target/acceptance/dumbbell.pdf", "--output=key=target/acceptance/dumbbell-key.svg" }, true);
    try contains(log, "plot dumbbell checks passed");
    const key = try check.read("target/acceptance/dumbbell-key.svg");
    // One nonzero shaft in the data and one in the combined legend sample.
    if (std.mem.count(u8, key, "stroke-dasharray=\"3 2\"") != 2) return error.WrongDumbbellStroke;
    _ = try check.process(&.{ "pdftoppm", "-r", "72", "-singlefile", "target/acceptance/dumbbell.pdf", "target/acceptance/dumbbell" }, true);
    const pixels = try raster.probePixels(try check.read("target/acceptance/dumbbell.ppm"));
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
