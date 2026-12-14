//! Time the public contour operations, including destruction. The marker
//! case includes extracting the fill and stroke before expanding their union.
const std = @import("std");
const core = @import("drawing");
const Path = core.Path;
const region = core.region;
const Case = enum { circle, outlined_marker, ellipse, inset, rectangle, round_caps, inflection };
const options: region.Options = .{ .join = .round, .cap = .round };

fn input(a: std.mem.Allocator, case: Case) !Path {
    switch (case) {
        .circle, .outlined_marker => return Path.circle(a, .zero, 4),
        .ellipse, .inset => {
            var ellipse = try Path.circle(a, .zero, 10);
            errdefer ellipse.deinit();
            try ellipse.transform(core.geometry.Transform.scaling(2, 1).then(.rotation(0.37)));
            return ellipse;
        },
        .rectangle => return Path.rectangle(a, .zero, 24, 12),
        .round_caps, .inflection => {
            var line = Path.init(a);
            errdefer line.deinit();
            try line.moveTo(.zero);
            if (case == .round_caps) {
                try line.lineTo(.{ .x = 100, .y = 0 });
            } else {
                try line.cubicTo(.{ .x = 10, .y = 55 }, .{ .x = 70, .y = -30 }, .{ .x = 100, .y = 10 });
            }
            return line;
        },
    }
}

fn construct(a: std.mem.Allocator, case: Case, path: Path, picture: *const core.DisplayList) !Path {
    switch (case) {
        .round_caps, .inflection => return region.stroke(a, path, 2, options),
        .outlined_marker => {
            var painted = try region.coverage.extract(a, picture, options);
            defer painted.deinit();
            return region.offset(a, painted, 1, options);
        },
        .inset => return region.offset(a, path, -1, options),
        else => return region.offset(a, path, 1, options),
    }
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const trials = 5;
    const repeats = 8;
    std.debug.print("offset Zig {s} {s} tolerance={d} trials={d} repeats={d}\n", .{ @import("builtin").zig_version_string, @tagName(@import("builtin").mode), options.tolerance, trials, repeats });
    for (std.enums.values(Case)) |case| {
        var path = try input(a, case);
        defer path.deinit();
        var picture = core.DisplayList.init(a);
        defer picture.deinit();
        if (case == .outlined_marker) try picture.filldraw(path, .black, .{ .width = 0.7 }, .{});
        var warmup = try construct(a, case, path, &picture);
        defer warmup.deinit();
        const area = warmup.signedArea();
        if (!(area > 0) or !std.math.isFinite(area)) return error.InvalidCoverage;
        var times: [trials]f64 = undefined;
        for (&times) |*elapsed| {
            const start = std.Io.Clock.awake.now(init.io);
            for (0..repeats) |_| {
                var out = try construct(a, case, path, &picture);
                defer out.deinit();
                if (out.segments.items.len != warmup.segments.items.len) return error.OutputChanged;
                std.mem.doNotOptimizeAway(out.segments.items.ptr);
            }
            elapsed.* = @as(f64, @floatFromInt(start.durationTo(std.Io.Clock.awake.now(init.io)).toNanoseconds())) / 1e3 / repeats;
        }
        std.mem.sort(f64, &times, {}, std.sort.asc(f64));
        std.debug.print("{s} median_us={d:.3} segments={d} area={d:.6}\n", .{ @tagName(case), times[trials / 2], warmup.segmentCount(), area });
    }
}
