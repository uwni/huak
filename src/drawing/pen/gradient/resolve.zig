//! Bind an oriented paint to its centerline before spatial compositing.
//! This is the only pass that needs a measure, trace or colored ribbon.
const std = @import("std");
const DisplayList = @import("../../DisplayList.zig");
const Gradient = DisplayList.Gradient;
const PathGradient = Gradient.PathGradient;
const Path = @import("../../path/Path.zig");
const outline = @import("../outline.zig");
const Sampler = @import("Sampler.zig");
const Mesh = @import("Mesh.zig");
const ribbon = @import("ribbon.zig");
const linearize = @import("../../style/linearize.zig");

pub const Bound = struct {
    path: Path,
    style: DisplayList.Style,
};

/// Physical distance agrees with projection only along a monotone axis.
/// A shaped nib or a cap extending into a dash gap can displace the ink
/// along that axis. Source time can differ even on a straight cubic.
fn axialRamp(ink: *const PathGradient, path: Path, pen: *const DisplayList.Pen) ?Gradient {
    if (ink.coordinate != .arc_length or ink.space != .rgb) return null;
    if (pen.needsGeometry() or (pen.dash.len != 0 and pen.cap != .butt)) return null;
    const axis = Path.contours.linearAxis(path) orelse return null;
    const ramp: Gradient.Ramp = .{ .start = axis[0], .end = axis[1], .colors = ink.scale.colors, .offsets = ink.scale.positions };
    ramp.validate() catch return null;
    return .{ .linear = ramp };
}

/// A single local stroke or painted footprint borrowing the inputs and
/// workspace. A spatial paint already has all its coordinates. Distances
/// precede dash cutting. Later strips win at crossings, in traversal order.
pub fn resolve(workspace: *std.heap.ArenaAllocator, input: Path.Source, pen: *const DisplayList.Pen, options: outline.Options) !?Bound {
    try DisplayList.validateStyle(&.{ .pen = pen.* });
    const path = input.path;
    if (path.segments.len == 0 or (pen.width == 0 and !pen.needsGeometry()) or !pen.paint.hasInk()) return null;
    const ink = pen.paint.pathGradient() orelse return .{ .path = path, .style = .{ .pen = pen.* } };
    const geometry = options.forPen(pen);
    try geometry.validate();
    if (ink.coordinate != .arc_length) _ = try input.cursor();
    try Path.validateSegments(path.segments.view(), false);
    const allocator = workspace.allocator();
    var stroke = pen.*;
    if (ink.scale.colors.len == 1) {
        stroke.paint = .{ .color = ink.scale.colors[0] };
    } else if (axialRamp(ink, path, pen)) |ramp| {
        const gradient = try allocator.create(Gradient);
        gradient.* = ramp;
        stroke.paint = .{ .gradient = gradient };
    } else return footprint(allocator, input, pen, geometry, ink);
    return .{ .path = path, .style = .{ .pen = stroke } };
}

fn footprint(allocator: std.mem.Allocator, input: Path.Source, pen: *const DisplayList.Pen, geometry: outline.Options, ink: *const PathGradient) !?Bound {
    const nib = try pen.fixedNib();
    var axis = try Sampler.Axis.init(allocator, input, ink.coordinate, geometry);
    defer axis.deinit();
    var cut = if (pen.dash.len == 0) null else try axis.dashed(allocator, pen, geometry);
    defer if (cut) |*trace| trace.deinit();
    const center = if (cut) |*trace| trace.source() else axis.inputPath();
    if (center.path.segments.len == 0) return null;

    // Color stops subdivide the mesh alone. The outline sees only real
    // path commands, including actual dash ends and the original corners.
    const shape = try outline.strokeOutline(allocator, nib, center.path, geometry);
    if (shape.segments.len == 0) return null;
    // The RGB palette and mesh are borrowed until the workspace is reset.
    // Split the channel budget if both approximations are needed.
    const budget = if (ink.space == .oklab) PathGradient.interpolationBudget(ink.coordinate, ink.color_tolerance) else ink.color_tolerance;
    const scale = if (ink.space == .rgb) ink.scale else (linearize.palette(allocator, ink.scale, ink.space, null, .{
        .tolerance = budget,
        .max_segments = geometry.max_segments,
        .max_depth = geometry.max_depth,
    }) catch |err| switch (err) {
        error.DepthLimit => return error.StrokeWorkLimit,
        error.SegmentLimit, error.WorkLimit => return error.GeometryWorkLimit,
        else => return err,
    }).scale;
    var mesh = Mesh.init(allocator, scale.colors, budget, @min(geometry.max_segments, geometry.max_vertices / 16));
    const sampler: Sampler = .{ .axis = &axis, .scale = scale, .tolerance = budget, .max_depth = geometry.max_depth, .mesh = &mesh };
    try ribbon.trace(&sampler, center, pen, geometry);
    const gradient = try allocator.create(Gradient);
    gradient.* = try mesh.gradient() orelse return null;
    return .{ .path = shape, .style = .{ .fill = .{ .gradient = gradient } } };
}
