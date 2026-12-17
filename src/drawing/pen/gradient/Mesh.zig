//! One mesh, with either direct RGB corners or a scalar field through a
//! shared palette. Each append reserves its geometry and paint together.
const std = @import("std");
const style = @import("../../style.zig");
const DisplayList = @import("../../DisplayList.zig");
const Path = @import("../../path/Path.zig");
const Color = style.Color;
const Gradient = style.Gradient;
const Sample = Gradient.Scale.Sample;
const Mesh = @This();

pub const Net = [16]Path.Point;
const RGB = std.MultiArrayList(struct { points: Net, colors: [4]Color });
const Scalar = std.MultiArrayList(struct { points: Net, values: [16]f64 });

allocator: std.mem.Allocator,
limit: usize,
data: union(enum) {
    rgb: RGB,
    field: struct {
        patches: Scalar = .empty,
        palette: []const Color,
        tolerance: f64,
    },
},

pub fn init(allocator: std.mem.Allocator, palette: []const Color, tolerance: f64, limit: usize) Mesh {
    return .{
        .allocator = allocator,
        .limit = limit,
        .data = if (style.allOpaque(palette))
            .{ .rgb = .empty }
        else
            .{ .field = .{ .palette = palette, .tolerance = tolerance } },
    };
}

pub fn deinit(self: *Mesh) void {
    switch (self.data) {
        .rgb => |*rgb| rgb.deinit(self.allocator),
        .field => |*field| field.patches.deinit(self.allocator),
    }
}

pub fn add(self: *Mesh, net: Net, a: Sample, b: Sample) !void {
    switch (self.data) {
        .rgb => |*rgb| {
            if (rgb.len == self.limit) return error.GeometryWorkLimit;
            try rgb.append(self.allocator, .{ .points = net, .colors = .{ a.color, a.color, b.color, b.color } });
        },
        .field => |*field| {
            if (field.patches.len == self.limit) return error.GeometryWorkLimit;
            // Linear in u within each stop interval. At a hard stop the
            // next strip jumps over the interval between the two limits.
            var values: [16]f64 = undefined;
            for (0..4) |i| {
                const u = @as(f64, @floatFromInt(i)) / 3;
                values[4 * i ..][0..4].* = @splat(std.math.lerp(a.level, b.level, u));
            }
            try field.patches.append(self.allocator, .{ .points = net, .values = values });
        },
    }
}

pub fn fill(self: *const Mesh, result: *DisplayList, shape: Path) !void {
    switch (self.data) {
        .rgb => |rgb| {
            if (rgb.len == 0) return;
            const paint: Gradient = .{ .color_patches = .{ .points = rgb.items(.points), .colors = rgb.items(.colors) } };
            try result.fill(shape, .{ .gradient = &paint }, .{});
        },
        .field => |field| {
            if (field.patches.len == 0) return;
            const levels = try self.allocator.alloc(f64, field.palette.len);
            defer self.allocator.free(levels);
            for (levels, 0..) |*level, i| level.* = @floatFromInt(i);
            const paint: Gradient = .{ .patches = .{
                .points = field.patches.items(.points),
                .values = field.patches.items(.values),
                .stops = .{ .levels = levels, .colors = field.palette },
                .tolerance = field.tolerance,
            } };
            try result.fill(shape, .{ .gradient = &paint }, .{});
        },
    }
}
