//! Answering the shading engine's batches of surface questions from the view and the model: the shading.Surfaces table of this backend.
const std = @import("std");
const c = @import("space_c");
const g = @import("../../geometry.zig");
const shading = @import("../shading.zig");
const Model = @import("../Model.zig");
const View = Model.View;
const QueryError = shading.Surfaces.QueryError;

pub const surface_queries: shading.Surfaces.VTable = .{ .info = info, .look = lookAt, .turns = turns, .roots = roots };

fn query(code: c_int) QueryError!void {
    return switch (code) {
        c.HUAK_SPACE_OK => {},
        c.HUAK_SPACE_OUT_OF_MEMORY => error.OutOfMemory,
        else => error.SurfaceQueryFailed,
    };
}

fn of(ptr: *anyopaque) *View {
    return @ptrCast(@alignCast(ptr));
}

fn info(ptr: *anyopaque, f: shading.Face) QueryError!shading.Info {
    return of(ptr).model.face(f.source, f.index) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.ProjectionFailed => error.SurfaceQueryFailed,
    };
}

comptime {
    std.debug.assert(@sizeOf(g.Point) == @sizeOf(c.HuakUV) and @alignOf(g.Point) == @alignOf(c.HuakUV));
    std.debug.assert(@offsetOf(g.Point, "x") == @offsetOf(c.HuakUV, "u") and @offsetOf(g.Point, "y") == @offsetOf(c.HuakUV, "v"));
    std.debug.assert(@sizeOf([2]g.Point) == @sizeOf(c.HuakSegment) and @alignOf([2]g.Point) == @alignOf(c.HuakSegment));
    std.debug.assert(@offsetOf(c.HuakSegment, "from") == 0 and @offsetOf(c.HuakSegment, "to") == @sizeOf(g.Point));
}

fn lookAt(ptr: *anyopaque, allocator: std.mem.Allocator, f: shading.Face, uv: []const g.Point, out: []shading.Look) QueryError!void {
    const self = of(ptr);
    const found = try allocator.alloc(c.HuakSample, uv.len);
    defer allocator.free(found);
    const t, const h, const m, const n = self.call();
    const parameters: [*]const c.HuakUV = @ptrCast(uv.ptr);
    try query(t.samples.?(h, f.source, f.index, parameters, uv.len, found.ptr, m, n));
    for (found, out) |sample, *result| result.* = .{ .x = sample.look.x, .y = sample.look.y, .depth = sample.look.depth, .normal = if (sample.defined != 0) side(f, sample.normal) else null };
}

/// A normal of `f`'s face as the side `f` names sees it.
fn side(f: shading.Face, v: shading.Vec3) shading.Vec3 {
    return if (f.back) .{ -v[0], -v[1], -v[2] } else v;
}

fn turns(ptr: *anyopaque, allocator: std.mem.Allocator, f: shading.Face, uv: []const g.Point, out: []?shading.Turn) QueryError!void {
    const self = of(ptr);
    const found = try allocator.alloc(c.HuakNormalTurn, uv.len);
    defer allocator.free(found);
    const model = self.model;
    const parameters: [*]const c.HuakUV = @ptrCast(uv.ptr);
    try query(model.vtable.normal_turns.?(model.handle, f.source, f.index, parameters, uv.len, found.ptr, model.message, model.message.len));
    for (found, out) |turn, *result| result.* = if (turn.defined != 0) .{ .du = side(f, turn.du), .dv = side(f, turn.dv) } else null;
}

fn roots(ptr: *anyopaque, allocator: std.mem.Allocator, f: shading.Face, segments: []const [2]g.Point, direction: shading.Vec3, value: f64, tolerance: f64, out: []?f64) QueryError!void {
    const self = of(ptr);
    const found = try allocator.alloc(f64, segments.len);
    defer allocator.free(found);
    const model = self.model;
    // On the back, n·direction = value where the face's own normal gives -value.
    const level = if (f.back) -value else value;
    const native: [*]const c.HuakSegment = @ptrCast(segments.ptr);
    try query(model.vtable.roots.?(model.handle, f.source, f.index, native, segments.len, &direction, level, tolerance, found.ptr, model.message, model.message.len));
    for (found, out) |s, *result| result.* = if (std.math.isNan(s)) null else s;
}
