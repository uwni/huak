//! Patches with a color at each corner (see `style.Gradient.ColorPatches`):
//! made from colorings of tensor-product Bézier patches, for outputs that
//! draw colors at patch corners but no color function, and lowered to fields
//! along lines in color space for outputs that draw only scalar fields.
//!
//! A scalar field is bicubic. Only the output corner colors are bilinear.
//! See color_patches/field.zig for the restriction and error enclosure.
//!
//! Splitting is in a patch's own parameters, in halves along each parameter
//! that something varies in, and exact: each piece is the restriction of the
//! patch's net, found by de Casteljau's algorithm. A piece never splits more
//! than `max_depth` times.
const std = @import("std");
const g = @import("geometry.zig");
const style = @import("style.zig");
const enclosure = @import("enclosure.zig");
const fields = @import("color_patches/field.zig");
const Workers = @import("workers");
const Color = style.Color;
const Gradient = style.Gradient;
const Real = enclosure.Real;
const Enclosure = enclosure.Enclosure;
const Rgba = enclosure.Rgba;

/// Color patches lowered to pieces whose colors lie along lines.
pub const scalar = @import("color_patches/scalar.zig");

pub const Error = error{ InvalidPatches, GeometryWorkLimit, OutOfMemory };
pub const ComposeError = Error || std.Io.Cancelable;

pub const ComposeOptions = struct {
    tolerance: f64,
    max_patches: usize,
    workers: Workers = .serial,
};

/// How often a piece may split.
pub const max_depth = 12;

/// Affine parameterization of an axis-aligned tensor patch. Preserve
/// endpoints even for translated boxes with very different magnitudes.
pub fn plane(lo: g.Point, hi: g.Point) [16]g.Point {
    const line = g.Cubic.line(lo, hi);
    const controls = [_]g.Point{ lo, line.p1, line.p2, hi };
    var net: [16]g.Point = undefined;
    for (controls, 0..) |u, i| for (controls, 0..) |v, j| {
        net[i * 4 + j] = .{ .x = u.x, .y = v.y };
    };
    return net;
}

/// Corner order of `ColorPatches.colors`: (u, v) = (0, 0), (0, 1), (1, 1),
/// (1, 0), and the indices of those corners in a net.
pub const corner_uv = [4][2]f64{ .{ 0, 0 }, .{ 0, 1 }, .{ 1, 1 }, .{ 1, 0 } };
pub const corner_index = [4]u8{ 0, 3, 15, 12 };

/// The net of a patch's restriction to [u0, u1] x [v0, v1]. Point i * 4 + j
/// weighs B_i(u) B_j(v).
pub fn subnet(net: *const [16]g.Point, u: [2]f64, v: [2]f64) [16]g.Point {
    if (u[0] == 0 and u[1] == 1 and v[0] == 0 and v[1] == 1) return net.*;
    var across: [16]g.Point = undefined;
    for (0..4) |j| {
        const curve: g.Cubic = .{ .p0 = net[j], .p1 = net[4 + j], .p2 = net[8 + j], .p3 = net[12 + j] };
        const part = curve.trimmed(u[0], u[1]) catch unreachable;
        across[j] = part.p0;
        across[4 + j] = part.p1;
        across[8 + j] = part.p2;
        across[12 + j] = part.p3;
    }
    var result: [16]g.Point = undefined;
    for (0..4) |i| {
        const curve: g.Cubic = .{ .p0 = across[i * 4], .p1 = across[i * 4 + 1], .p2 = across[i * 4 + 2], .p3 = across[i * 4 + 3] };
        const part = curve.trimmed(v[0], v[1]) catch unreachable;
        result[i * 4] = part.p0;
        result[i * 4 + 1] = part.p1;
        result[i * 4 + 2] = part.p2;
        result[i * 4 + 3] = part.p3;
    }
    return result;
}

/// Bilinear interpolation of values at the corners, in `corner_uv` order.
pub fn bilinear(corners: [4]f64, u: f64, v: f64) f64 {
    return (1 - u) * (1 - v) * corners[0] + (1 - u) * v * corners[1] + u * v * corners[2] + u * (1 - v) * corners[3];
}

pub fn bilinearColor(corners: [4]Color, u: f64, v: f64) Color {
    var result: Color = .{};
    inline for (.{ "r", "g", "b", "a" }) |channel| {
        @field(result, channel) = bilinear(.{ @field(corners[0], channel), @field(corners[1], channel), @field(corners[2], channel), @field(corners[3], channel) }, u, v);
    }
    return result;
}

/// Owned arrays of color patches.
pub const Owned = struct {
    points: [][16]g.Point,
    colors: [][4]Color,

    pub fn deinit(self: Owned, allocator: std.mem.Allocator) void {
        allocator.free(self.points);
        allocator.free(self.colors);
    }

    pub fn view(self: Owned) Gradient.ColorPatches {
        return .{ .points = self.points, .colors = self.colors };
    }
};

/// Collects pieces in order, within a budget.
pub const Builder = struct {
    allocator: std.mem.Allocator,
    points: std.ArrayList([16]g.Point) = .empty,
    colors: std.ArrayList([4]Color) = .empty,
    max_patches: usize,

    pub fn deinit(self: *Builder) void {
        self.points.deinit(self.allocator);
        self.colors.deinit(self.allocator);
    }

    pub fn add(self: *Builder, net: [16]g.Point, colors: [4]Color) Error!void {
        if (self.points.items.len >= self.max_patches) return error.GeometryWorkLimit;
        try self.points.append(self.allocator, net);
        try self.colors.append(self.allocator, colors);
    }

    pub fn finish(self: *Builder) Error!Owned {
        const points = try self.points.toOwnedSlice(self.allocator);
        errdefer self.allocator.free(points);
        return .{ .points = points, .colors = try self.colors.toOwnedSlice(self.allocator) };
    }
};

/// The parameters a piece varies in.
pub const Split = struct { u: bool, v: bool };

/// Whether values at the corners, in `corner_uv` order, vary in u and in v.
pub fn variation(comptime T: type, corners: [4]T) Split {
    const eql = std.meta.eql;
    return .{ .u = !eql(corners[0], corners[3]) or !eql(corners[1], corners[2]), .v = !eql(corners[0], corners[1]) or !eql(corners[3], corners[2]) };
}

/// Splits [u0, u1] x [v0, v1] of a patch until `context.accept(u, v)` holds,
/// in halves along each parameter in `split`, the ones the patch varies in,
/// and hands each accepted piece to `context.emit(u, v)`: in increasing v
/// and then u, the order in which a PDF patch mesh paints a patch.
pub fn subdivide(context: anytype, split: Split, u: [2]f64, v: [2]f64, depth: usize) Error!void {
    if (try context.accept(u, v)) return context.emit(u, v);
    if (depth == max_depth or (!split.u and !split.v)) return error.GeometryWorkLimit;
    const um = (u[0] + u[1]) / 2;
    const vm = (v[0] + v[1]) / 2;
    const us: []const [2]f64 = if (split.u) &.{ .{ u[0], um }, .{ um, u[1] } } else &.{u};
    const vs: []const [2]f64 = if (split.v) &.{ .{ v[0], vm }, .{ vm, v[1] } } else &.{v};
    for (vs) |part_v| for (us) |part_u| try subdivide(context, split, part_u, part_v, depth + 1);
}

/// What colors patches: a field colored by stops, with sixteen coefficients
/// for each patch, or colors at the corners of each, in `corner_uv` order.
pub const Coloring = union(enum) {
    field: struct { values: []const [16]f64, stops: Gradient.Stops },
    corners: []const [4]Color,
};

/// Colors at the corners of `nets`, within `options.tolerance` of a composite of
/// colorings of them: `combine.colorInto(comptime T, colors: []const Rgba(T),
/// out: *Rgba(T))` (or `combine.color(comptime T, colors: []const Rgba(T))
/// Rgba(T)`) gives the opaque color where the colorings have `colors`,
/// computed with T either `enclosure.Real` or `enclosure.Enclosure`, of
/// degree at most `enclosure.max_degree` in each parameter. Arrays are owned
/// by `allocator`.
pub fn compose(allocator: std.mem.Allocator, nets: []const [16]g.Point, colorings: []const Coloring, combine: anytype, options: ComposeOptions) ComposeError!Owned {
    var builder: Builder = .{ .allocator = allocator, .max_patches = options.max_patches };
    defer builder.deinit();
    try composeInto(&builder, nets, colorings, combine, options);
    return builder.finish();
}

/// Like `compose`, returning slices directly backed by `arena` without a
/// shrinking `toOwnedSlice` copy.
pub fn composeArena(arena: std.mem.Allocator, nets: []const [16]g.Point, colorings: []const Coloring, combine: anytype, options: ComposeOptions) ComposeError!Gradient.ColorPatches {
    var builder: Builder = .{ .allocator = arena, .max_patches = options.max_patches };
    try composeInto(&builder, nets, colorings, combine, options);
    return .{ .points = builder.points.items, .colors = builder.colors.items };
}

const min_parallel_chunk = 256;
const max_chunks = 32;

fn composeInto(builder: *Builder, nets: []const [16]g.Point, colorings: []const Coloring, combine: anytype, options: ComposeOptions) ComposeError!void {
    if (!(options.tolerance > 0) or colorings.len == 0) return error.InvalidPatches;
    for (colorings) |coloring| switch (coloring) {
        .field => |field| if (field.values.len != nets.len) return error.InvalidPatches,
        .corners => |corners| if (corners.len != nets.len) return error.InvalidPatches,
    };
    if (nets.len > builder.max_patches) return error.GeometryWorkLimit;
    const chunk_count = options.workers.chunkCount(nets.len, min_parallel_chunk, max_chunks);
    if (chunk_count > 1) return composeParallel(builder, nets, colorings, combine, options, chunk_count);
    try builder.points.ensureUnusedCapacity(builder.allocator, nets.len);
    try builder.colors.ensureUnusedCapacity(builder.allocator, nets.len);
    try composeRange(builder, nets, 0, nets.len, colorings, combine, options.tolerance);
}

fn composeParallel(builder: *Builder, nets: []const [16]g.Point, colorings: []const Coloring, combine: anytype, options: ComposeOptions, chunk_count: usize) ComposeError!void {
    const Combine = @TypeOf(combine);
    const Chunk = struct {
        builder: Builder,
        err: ?Error = null,
    };
    const Shared = struct {
        chunks: []Chunk,
        nets: []const [16]g.Point,
        colorings: []const Coloring,
        combine: Combine,
        tolerance: f64,

        fn one(self: *@This(), index: usize) bool {
            const chunk = &self.chunks[index];
            const range = Workers.chunkRange(self.nets.len, self.chunks.len, index);
            chunk.builder.points.ensureUnusedCapacity(chunk.builder.allocator, range.end - range.start) catch |e| {
                chunk.err = e;
                return false;
            };
            chunk.builder.colors.ensureUnusedCapacity(chunk.builder.allocator, range.end - range.start) catch |e| {
                chunk.err = e;
                return false;
            };
            composeRange(&chunk.builder, self.nets, range.start, range.end, self.colorings, self.combine, self.tolerance) catch |e| {
                chunk.err = e;
                return false;
            };
            return true;
        }
    };
    var chunks: [max_chunks]Chunk = undefined;
    for (chunks[0..chunk_count]) |*chunk| {
        chunk.* = .{ .builder = .{ .allocator = std.heap.page_allocator, .max_patches = builder.max_patches } };
    }
    defer for (chunks[0..chunk_count]) |*chunk| chunk.builder.deinit();
    var shared: Shared = .{
        .chunks = chunks[0..chunk_count],
        .nets = nets,
        .colorings = colorings,
        .combine = combine,
        .tolerance = options.tolerance,
    };
    try options.workers.run(chunk_count, &shared, Shared.one);
    var total: usize = 0;
    for (chunks[0..chunk_count]) |*chunk| {
        if (chunk.err) |e| return e;
        total += chunk.builder.points.items.len;
        if (builder.points.items.len + total > builder.max_patches) return error.GeometryWorkLimit;
    }
    try builder.points.ensureUnusedCapacity(builder.allocator, total);
    try builder.colors.ensureUnusedCapacity(builder.allocator, total);
    for (chunks[0..chunk_count]) |*chunk| {
        builder.points.appendSliceAssumeCapacity(chunk.builder.points.items);
        builder.colors.appendSliceAssumeCapacity(chunk.builder.colors.items);
    }
}

fn composeRange(builder: *Builder, nets: []const [16]g.Point, start: usize, end: usize, colorings: []const Coloring, combine: anytype, tolerance: f64) Error!void {
    const Combine = @TypeOf(combine);
    const has_into = @hasDecl(Combine, "colorInto");
    // One scratch buffer per worker, reused by every subdivision.
    const leaves_buffer = try builder.allocator.alloc(Rgba(Enclosure), colorings.len);
    defer builder.allocator.free(leaves_buffer);
    const corner_buffer = try builder.allocator.alloc(Rgba(Real), 4 * colorings.len);
    defer builder.allocator.free(corner_buffer);
    const Piece = struct {
        leaves: []Rgba(Enclosure),
        corner_buffer: []Rgba(Real),
        builder: *Builder,
        net: *const [16]g.Point,
        colorings: []const Coloring,
        patch: usize,
        combine: Combine,
        tolerance: f64,

        fn colors(self: *const @This(), corners: []const [4]Color, u: [2]f64, v: [2]f64) [4]Color {
            var result: [4]Color = undefined;
            for (corner_uv, &result) |uv, *out| out.* = bilinearColor(corners[self.patch], u[@intFromFloat(uv[0])], v[@intFromFloat(uv[1])]);
            return result;
        }
        pub fn accept(self: *const @This(), u: [2]f64, v: [2]f64) Error!bool {
            const leaves = self.leaves;
            for (self.colorings, leaves[0..self.colorings.len], 0..) |coloring, *leaf, index| switch (coloring) {
                .field => |field| {
                    const net = fields.restrict(&field.values[self.patch], u, v);
                    fields.encloseInto(field.stops, net, index, leaf);
                    for (corner_index, 0..) |k, j| enclosure.constantsInto(Real, field.stops.at(net[k]), &self.corner_buffer[j * self.colorings.len + index]);
                },
                .corners => |corners| {
                    const samples = self.colors(corners, u, v);
                    fields.bilinearEnclosureInto(samples, leaf);
                    for (samples, 0..) |c, j| enclosure.constantsInto(Real, c, &self.corner_buffer[j * self.colorings.len + index]);
                },
            };
            var composite: Rgba(Enclosure) = undefined;
            if (has_into) {
                self.combine.colorInto(Enclosure, leaves[0..self.colorings.len], &composite);
            } else {
                composite = self.combine.color(Enclosure, leaves[0..self.colorings.len]);
            }
            return @max(composite.r.interpolationError(), composite.g.interpolationError(), composite.b.interpolationError()) <= self.tolerance;
        }
        pub fn emit(self: *const @This(), u: [2]f64, v: [2]f64) Error!void {
            var corners: [4][]Rgba(Real) = undefined;
            for (&corners, 0..) |*corner, i| corner.* = self.corner_buffer[i * self.colorings.len ..][0..self.colorings.len];
            var result: [4]Color = undefined;
            for (&corners, &result) |corner, *color| {
                var composite: Rgba(Real) = undefined;
                if (has_into) {
                    self.combine.colorInto(Real, corner[0..self.colorings.len], &composite);
                } else {
                    composite = self.combine.color(Real, corner[0..self.colorings.len]);
                }
                color.* = .{ .r = std.math.clamp(composite.r.value, 0, 1), .g = std.math.clamp(composite.g.value, 0, 1), .b = std.math.clamp(composite.b.value, 0, 1) };
            }
            try self.builder.add(subnet(self.net, u, v), result);
        }
    };
    for (nets[start..end], start..) |*net, k| {
        var split: Split = .{ .u = false, .v = false };
        for (colorings) |coloring| {
            const varies = switch (coloring) {
                .field => |field| fields.variation(&field.values[k]),
                .corners => |corners| variation(Color, corners[k]),
            };
            split = .{ .u = split.u or varies.u, .v = split.v or varies.v };
        }
        const piece: Piece = .{ .leaves = leaves_buffer, .corner_buffer = corner_buffer, .builder = builder, .net = net, .colorings = colorings, .patch = k, .combine = combine, .tolerance = tolerance };
        try subdivide(&piece, split, .{ 0, 1 }, .{ 0, 1 }, 0);
    }
}

/// An opaque field as colors at patch corners, within `tolerance` of its
/// stops. Arrays are owned by `allocator`.
pub fn fromField(allocator: std.mem.Allocator, patches: Gradient.Patches, tolerance: f64, max_patches: usize) Error!Owned {
    if (!patches.stops.isOpaque()) return error.InvalidPatches;
    const Itself = struct {
        pub fn color(_: @This(), comptime T: type, colors: []const Rgba(T)) Rgba(T) {
            return colors[0];
        }
    };
    return compose(allocator, patches.points, &.{.{ .field = .{ .values = patches.values, .stops = patches.stops } }}, Itself{}, .{ .tolerance = tolerance, .max_patches = max_patches }) catch |err| switch (err) {
        error.Canceled => unreachable,
        else => |e| e,
    };
}

test {
    _ = @import("color_patches/compose_test.zig");
    _ = @import("color_patches/scalar_test.zig");
}
