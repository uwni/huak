//! Physical pens resolved with the existing geometry algorithms. Ordinary
//! strokes already have a native representation and need no intermediate plan.
const std = @import("std");
const g = @import("../../drawing/geometry.zig");
const DisplayList = @import("../../drawing/DisplayList.zig");
const Path = @import("../../drawing/path/Path.zig");
const pens = @import("../../drawing/pen/root.zig");

pub fn checkOutputPrecision(path: *const Path, tolerance: f64) !void {
    var magnitude: f64 = 0;
    var iter = path.segments.iterator();
    while (iter.next()) |segment| switch (segment) {
        .move, .line => |p| magnitude = @max(magnitude, @abs(p.x), @abs(p.y)),
        .arc => |arc| {
            const bounds = arc.bounds();
            magnitude = @max(magnitude, @abs(bounds.min.x), @abs(bounds.min.y), @abs(bounds.max.x), @abs(bounds.max.y));
        },
        .cubic => |c| {
            for ([_]g.Point{ c.c1, c.c2, c.end }) |p| magnitude = @max(magnitude, @abs(p.x), @abs(p.y));
        },
        .close => {},
    };
    // The pinned Typst PDF backend stores controls as binary32. Casting and
    // shortest-decimal formatting each consume at most half a binary32 ulp.
    // SVG writes relative coordinates to nine decimal places. Errors of
    // successive endpoints can accumulate. The convex hull property extends
    // the control-point bound to every point of the resulting Bézier curve.
    const count: f64 = @floatFromInt(path.segments.len);
    const pdf = 2 * (magnitude * std.math.floatEps(f32) + std.math.floatMin(f32));
    const svg = count * (1e-9 + 8 * std.math.floatEps(f64) * magnitude);
    if (magnitude > std.math.floatMax(f32) or @max(pdf, svg) > tolerance * 0.25) return error.OutputPrecisionRange;
}

// Keep erasure and export on the same geometric tolerance; only encoded
// coordinates have to satisfy the remaining output precision budget.
fn geometryTolerance(tolerance: f64) f64 {
    return tolerance * 0.75;
}

pub fn strokeFootprint(allocator: std.mem.Allocator, curve: Path, pen: *const DisplayList.Pen, tolerance: ?f64) !Path {
    const geometric = if (pen.motion) |motion| geometryTolerance(tolerance orelse motion.tolerance) else tolerance;
    return pens.footprint(allocator, curve, pen, geometric);
}

pub fn resolvePath(allocator: std.mem.Allocator, center: Path, style: *const DisplayList.Style, options: pens.StrokeOptions) !pens.Stroke {
    const pen = &style.pen.?;
    var settings = options;
    if (pen.motion) |motion| settings.tolerance = geometryTolerance(motion.tolerance);
    const representation: pens.Representation = if (style.gradientFor(.stroke) != null) .outline else .normalized_stroke;
    return pens.resolveStroke(allocator, center, pen, settings, representation);
}

/// A native stroke or a spatially painted footprint, in the stroke workspace.
pub const Prepared = struct {
    path: Path,
    style: DisplayList.Style,
    transform: ?g.Transform = null,
};

/// Geometry and any synthesized paint are borrowed until the next stroke.
/// Fitting a page uses them directly, without encoding coordinates.
pub fn prepare(workspace: *std.heap.ArenaAllocator, input: Path.Source, style: *const DisplayList.Style, options: pens.StrokeOptions) !?Prepared {
    const pen = &style.pen.?;
    if (pen.paint.pathGradient() != null) {
        const bound = try pens.resolvePaint(workspace, input, pen, options) orelse return null;
        if (bound.style.pen) |*brush| {
            if (brush.resolvesStroke()) return geometry(workspace.allocator(), bound.path, &bound.style, options);
        }
        return .{ .path = bound.path, .style = bound.style };
    }
    return geometry(workspace.allocator(), input.path, style, options);
}

fn geometry(allocator: std.mem.Allocator, center: Path, style: *const DisplayList.Style, options: pens.StrokeOptions) !?Prepared {
    const stroke = try resolvePath(allocator, center, style, options);
    if (stroke.transform == null and stroke.path.segments.len == 0) return null;
    const pen = &style.pen.?;
    // Normalization leaves a unit circular stroke. The kernel applied dashes.
    return .{ .path = stroke.path, .transform = stroke.transform, .style = if (stroke.transform != null)
        .{ .pen = .{ .paint = pen.paint, .cap = pen.cap, .join = pen.join, .miter_limit = pen.miter_limit } }
    else
        .{ .fill = pen.paint } };
}

/// Use the same prepared shape for bounds and output. The independent
/// underlying fill can survive an empty or fully transparent stroke.
pub fn inkBounds(stroke: ?*const Prepared, segments: Path.View, style: *const DisplayList.Style, transform: g.Transform) !?g.BBox {
    if (stroke) |s| if (s.style.pen != null) return DisplayList.pathBounds(segments, style.pen, transform);
    const ink = if (stroke) |s| try Path.paintedBounds(s.path.segments.view(), transform) else null;
    if (style.fill != null) if (try Path.paintedBounds(segments, transform)) |fill|
        return if (ink) |edge| fill.unite(edge) else fill;
    return ink;
}

/// The stroke of an owned copy of `segments`.
fn strokeOf(segments: Path.View, pen: DisplayList.Pen) !pens.Stroke {
    var center = Path.init(std.testing.allocator);
    defer center.deinit();
    try center.segments.appendView(std.testing.allocator, segments);
    return resolvePath(std.testing.allocator, center, &.{ .pen = pen }, .{});
}

test "ellipse normalization preserves centerline and physical nib offset" {
    const original = Path.View.literal(&.{ .{ .move = .{ .x = 16, .y = 20 } }, .{ .line = .{ .x = 80, .y = 20 } } });
    const pen: DisplayList.Pen = .{ .nib = .{ .ellipse = .{ .a = 8, .d = 2, .e = 3, .f = 4 } }, .cap = .round, .join = .round };
    var stroke = try strokeOf(original, pen);
    defer stroke.path.deinit();
    const transform = stroke.transform.?.then(g.Transform.translation(10, 30));
    try std.testing.expectEqualDeep(g.Point{ .x = 29, .y = 54 }, transform.apply(stroke.path.segments.get(0).move));
    try std.testing.expectEqualDeep(g.Point{ .x = 93, .y = 54 }, transform.apply(stroke.path.segments.get(1).line));
}

test "polygon nib cap styles reach the computed stroke outline" {
    const segments = Path.View.literal(&.{ .{ .move = .{ .x = 0, .y = 0 } }, .{ .line = .{ .x = 10, .y = 0 } } });
    const vertices = [_]g.Point{ .{ .x = -2, .y = -1 }, .{ .x = 2, .y = -1 }, .{ .x = 2, .y = 1 }, .{ .x = -2, .y = 1 } };
    for ([_]DisplayList.Cap{ .butt, .square }, [_]f64{ -2, -6 }) |cap, expected_min| {
        const pen: DisplayList.Pen = .{ .nib = .{ .polygon = &vertices }, .cap = cap, .join = .bevel };
        var stroke = try strokeOf(segments, pen);
        defer stroke.path.deinit();
        try std.testing.expect(stroke.transform == null);
        var minimum: f64 = std.math.inf(f64);
        var iter = stroke.path.segments.iterator();
        while (iter.next()) |segment| switch (segment) {
            .move, .line => |point| minimum = @min(minimum, point.x),
            else => {},
        };
        try std.testing.expectApproxEqAbs(expected_min, minimum, 0.002);
    }
}
