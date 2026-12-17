//! An opt-in stroke operation. The path and pen keep their ordinary layout.
//! Distances are measured before dashing. Source time follows the supplied
//! trace, including jumps at a closed dash seam and across pen lifts.
const std = @import("std");
const DisplayList = @import("../DisplayList.zig");
const Gradient = DisplayList.Gradient;
const Color = DisplayList.Color;
const Path = @import("../path/Path.zig");
const outline = @import("outline.zig");
const Sampler = @import("gradient/Sampler.zig");
const Mesh = @import("gradient/Mesh.zig");
const ribbon = @import("gradient/ribbon.zig");
const rgb = @import("gradient/rgb.zig");
const PathGradient = @This();

pub const Domain = struct { from: [2]f64, to: [2]f64 };
pub const Mapping = union(enum) {
    arc_length: Gradient.Coordinate.Scope,
    /// Null keeps original drawable-segment time. A domain can convert
    /// that time to a physical quantity such as instantaneous frequency.
    source: ?Domain,
};

coordinate: Mapping,
scale: Gradient.Scale,
space: Color.Space = .rgb,
/// Per-channel interpolation tolerance, independent of spatial tolerance.
/// OKLab conversion uses interior error estimates.
color_tolerance: f64 = Color.tolerance,

/// Physical distance agrees with projection only along a monotone axis.
/// A shaped nib or a cap extending into a dash gap can displace the ink
/// along that axis. Source time can differ even on a straight cubic.
fn axialRamp(self: PathGradient, path: Path, pen: *const DisplayList.Pen) ?Gradient {
    if (self.coordinate != .arc_length or self.space != .rgb) return null;
    if (pen.needsGeometry() or (pen.dash.len != 0 and pen.cap != .butt)) return null;
    const axis = Path.contours.linearAxis(path) orelse return null;
    const ramp: Gradient.Ramp = .{ .start = axis[0], .end = axis[1], .colors = self.scale.colors, .offsets = self.scale.positions };
    ramp.validate() catch return null;
    return .{ .linear = ramp };
}

/// Return an owned picture. The gradient supplies the paint, the pen the
/// geometry. The caller may release all inputs as soon as this returns.
/// Varying colors require a fixed nib. At crossings later strips win.
/// An unresolved tangent or a subdivision limit reports StrokeWorkLimit.
pub fn stroke(self: PathGradient, allocator: std.mem.Allocator, input: Path.Source, pen: DisplayList.Pen, options: outline.Options) !DisplayList {
    try self.scale.validate();
    if (!(self.color_tolerance > 0) or !std.math.isFinite(self.color_tolerance)) return error.InvalidTolerance;
    var style = pen;
    style.paint = .{ .color = self.scale.colors[0] };
    try DisplayList.validateStyle(&.{ .pen = style });
    const geometry = options.forPen(&pen);
    try geometry.validate();
    if (self.coordinate == .source) {
        _ = try input.cursor();
        if (self.coordinate.source) |domain| {
            const first = try Gradient.Coordinate.scalar(domain.from[0]);
            _ = try first.remap(domain.from, domain.to);
        }
    }
    var result = DisplayList.init(allocator);
    errdefer result.deinit();
    if (input.path.segments.len == 0 or (pen.width == 0 and !pen.needsGeometry())) return result;
    try Path.validateSegments(input.path.segments.view(), false);
    for (self.scale.colors) |color| {
        if (color.a > 0) break;
    } else return result;
    if (self.scale.colors.len == 1) {
        try result.draw(input.path, style, .{});
        return result;
    }
    if (self.axialRamp(input.path, &pen)) |gradient| {
        style.paint = .{ .gradient = &gradient };
        try result.draw(input.path, style, .{});
        return result;
    }
    try self.fillStroke(&result, input, &pen, geometry);
    return result;
}

fn fillStroke(self: PathGradient, result: *DisplayList, input: Path.Source, pen: *const DisplayList.Pen, geometry: outline.Options) !void {
    const allocator = result.storage.allocator;
    const nib = try pen.fixedNib();
    var axis = try Sampler.Axis.init(allocator, input, self.coordinate, geometry);
    defer axis.deinit();
    var cut = if (pen.dash.len == 0) null else try axis.dashed(allocator, pen, geometry);
    defer if (cut) |*trace| trace.deinit();
    const center = if (cut) |*trace| trace.source() else axis.inputPath();
    if (center.path.segments.len == 0) return;

    // Each color cut restricts the mesh alone. The outline sees only real
    // path commands, including actual dash ends and the original corners.
    var shape = try outline.strokeOutline(allocator, nib, center.path, geometry);
    defer shape.deinit();
    if (shape.segments.len == 0) return;
    var table: rgb.Table = .empty;
    defer table.deinit(allocator);
    // When both approximations are needed, split the channel budget
    // between the color space conversion and the distance metric.
    const budget = if (self.space == .oklab and axis == .arc_length) self.color_tolerance * 0.5 else self.color_tolerance;
    const scale = if (self.space == .rgb) self.scale else try rgb.linearize(allocator, &table, self.scale, budget, geometry.max_segments, geometry.max_depth);
    var mesh = Mesh.init(allocator, scale.colors, budget, @min(geometry.max_segments, geometry.max_vertices / 16));
    defer mesh.deinit();
    const sampler: Sampler = .{ .axis = &axis, .scale = scale, .tolerance = budget, .max_depth = geometry.max_depth, .mesh = &mesh };
    try ribbon.trace(&sampler, center, pen, geometry);
    try mesh.fill(result, shape);
}

test {
    _ = @import("gradient/stroke_test.zig");
}
