//! Restrict each strip to its color intervals without changing the outline.
//! The axis binds the chosen coordinate to its path before cutting dashes.
const std = @import("std");
const Path = @import("../../path/Path.zig");
const Span = Path.Source.Span;
const Measure = @import("../../path/Measure.zig");
const style = @import("../../style.zig");
const Coordinate = style.Gradient.Coordinate;
const Scale = style.Gradient.Scale;
const Sample = Scale.Sample;
const patches = @import("../../color_patches.zig");
const PathGradient = style.Gradient.PathGradient;
const dash = @import("../dash.zig");
const Options = @import("../outline.zig").Options;
const Mesh = @import("Mesh.zig");
const Sampler = @This();

pub const Axis = union(enum) {
    source: struct { input: Path.Source, domain: ?PathGradient.Domain },
    arc_length: struct { metric: Measure, scope: Coordinate.Scope },

    pub fn init(allocator: std.mem.Allocator, input: Path.Source, mapping: PathGradient.Mapping, options: Options) !Axis {
        return switch (mapping) {
            .source => .{ .source = .{ .input = input, .domain = null } },
            .mapped_source => |domain| .{ .source = .{ .input = input, .domain = domain } },
            .arc_length => |scope| .{ .arc_length = .{ .metric = try dash.measure(allocator, input.path, options), .scope = scope } },
        };
    }

    pub fn deinit(self: *Axis) void {
        if (self.* == .arc_length) self.arc_length.metric.deinit();
    }

    pub fn inputPath(self: *const Axis) Path.Source {
        return switch (self.*) {
            .source => |source| source.input,
            .arc_length => |*arc| .{ .path = Path.borrowed(arc.metric.allocator, arc.metric.source) },
        };
    }

    pub fn dashed(self: *const Axis, allocator: std.mem.Allocator, pen: *const style.Pen, options: Options) !Path.Source.Trace {
        return switch (self.*) {
            .source => |source| dash.withSource(allocator, source.input, pen.dash, pen.dash_phase, options),
            .arc_length => |*arc| dash.measuredTrace(allocator, &arc.metric, pen.dash, pen.dash_phase, options),
        };
    }

    fn at(self: *const Axis, span: Span, u: f64) !Coordinate {
        switch (self.*) {
            .source => |source| {
                const time = try Coordinate.source(span, u);
                const domain = source.domain orelse return time;
                return time.remap(domain.from, domain.to);
            },
            .arc_length => |*arc| {
                const distance = try arc.metric.distanceAtTime(span.at(u));
                return Coordinate.arcLengthAt(&arc.metric, span.contour, distance, arc.scope);
            },
        }
    }

    fn parameter(self: *const Axis, span: Span, fraction: f64) !f64 {
        if (self.* == .source) return fraction;
        const metric = &self.arc_length.metric;
        const begin = try metric.distanceAtTime(span.begin);
        const end = try metric.distanceAtTime(span.end);
        const point = try metric.sample(std.math.lerp(begin, end, fraction));
        return Coordinate.fraction(point.time, span.begin, span.end);
    }
};

axis: *const Axis,
scale: Scale,
tolerance: f64,
max_depth: usize,
mesh: *Mesh,

/// Split at every distinct stop, even if both ends have the same color
/// and the intervening variation is arbitrarily narrow.
pub fn ribbon(self: *const Sampler, net: *const Mesh.Net, span: Span) !void {
    const first = try self.axis.at(span, 0);
    const last = try self.axis.at(span, 1);
    var intervals = self.scale.intervals(first, last, .rgb);
    var lo: f64 = 0;
    while (intervals.next()) |piece| {
        const hi = if (piece.cut) |stop|
            try self.axis.parameter(span, Coordinate.fraction(stop, first.value, last.value))
        else
            1;
        if (!(hi > lo and hi <= 1)) return error.PrecisionRange;
        try self.refine(net, span, lo, hi, piece.start, piece.end, self.max_depth);
        lo = hi;
    }
}

fn fits(self: *const Sampler, span: Span, a: style.Color, b: style.Color) !bool {
    // Source time is affine within a strip. Distance is affine between
    // measure edges. In RGB the maximum error within a single color
    // interval is attained at one of those knots.
    if (self.axis.* == .source) return true;
    const arc = &self.axis.arc_length;
    const metric = &arc.metric;
    for (metric.edges[metric.firstEdgeAt(span.begin)..]) |edge| {
        if (edge.end_time >= span.end) break;
        if (edge.end_time <= span.begin) continue;
        const u = Coordinate.fraction(edge.end_time, span.begin, span.end);
        const at = try Coordinate.arcLengthAt(metric, span.contour, edge.end, arc.scope);
        const actual = self.scale.sample(at, .rgb);
        if (actual.maxDiff(a.lerp(b, u)) > self.tolerance) return false;
    }
    return true;
}

fn refine(self: *const Sampler, net: *const Mesh.Net, span: Span, lo: f64, hi: f64, a: Sample, b: Sample, depth: usize) !void {
    if (try self.fits(try span.cut(lo, hi), a.color, b.color)) {
        return self.mesh.add(patches.subnet(net, .{ lo, hi }, .{ 0, 1 }), a, b);
    }
    if (depth == 0) return error.StrokeWorkLimit;
    const mid = (lo + hi) * 0.5;
    if (mid == lo or mid == hi) return error.PrecisionRange;
    const center = self.scale.locate(try self.axis.at(span, mid), .right, .rgb);
    try self.refine(net, span, lo, mid, a, center, depth - 1);
    try self.refine(net, span, mid, hi, center, b, depth - 1);
}
