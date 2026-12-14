//! Binary64 curve Boolean operations and public coordinate-budget accounting.
const std = @import("std");
const Path = @import("../path/Path.zig");
const api = @import("root.zig");
const polynomial = @import("boolean/operation.zig");
const concentric = @import("boolean/concentric.zig");

/// Keep circular boundaries analytic through normalization and radial
/// composition. The general arrangement operates on polynomial curves.
pub fn combine(allocator: std.mem.Allocator, a: Path, b: Path, operation: api.Operation, options: api.Options) !Path {
    const expand_a = a.hasArcs();
    const expand_b = b.hasArcs();
    if (!expand_a and !expand_b) return polynomial.combine(allocator, a, b, operation, options);
    if (try vertexCount(a) +| try vertexCount(b) > options.max_vertices) return error.GeometryWorkLimit;
    if (try concentric.combine(allocator, a, b, operation, options)) |result| return result;
    // Match the spatial budget used by the stroke envelope for round
    // caps. Source span limits were checked before this conversion.
    const budget = options.tolerance * 0.0625;
    if (budget == 0) return error.PrecisionRange;
    var first = if (expand_a) try a.toCubics(allocator, budget) else a;
    defer if (expand_a) first.deinit();
    var second = if (expand_b) try b.toCubics(allocator, budget) else b;
    defer if (expand_b) second.deinit();
    var settings = options;
    settings.max_segments = options.max_vertices;
    return polynomial.combine(allocator, first, second, operation, settings);
}

pub fn vertexCount(path: Path) !usize {
    var count: usize = 0;
    for (0..path.segments.len) |i| count = std.math.add(usize, count, switch (path.segments.tag(i)) {
        .move, .line => @as(usize, 1),
        .arc, .cubic => @as(usize, 3),
        .close => @as(usize, 0),
    }) catch return error.GeometryWorkLimit;
    return count;
}
