//! Builtins for colors and gradients, the paints of fills and strokes.
const std = @import("std");
const g = @import("../../drawing/geometry.zig");
const DisplayList = @import("../../drawing/DisplayList.zig");
const types = @import("../types.zig");
const builtin = @import("../builtin.zig");
const Value = types.Value;
const Runtime = @import("../Runtime.zig");
const conversions = @import("conversions.zig");
const numeric = conversions.numeric;
const sequence = conversions.sequence;
const point = conversions.point;
const lengthPoints = conversions.lengthPoints;
const Color = DisplayList.Color;

fn spaceOf(value: ?Value) !Color.Space {
    const name = try conversions.string(value orelse return .rgb);
    return std.meta.stringToEnum(Color.Space, name) orelse error.InvalidColorSpace;
}

fn sample(self: *Runtime, scratch: std.mem.Allocator, arg: builtin.Arguments(.sample)) !Color {
    const space = try spaceOf(arg.space);
    const position = try numeric(arg.value);
    if (!std.math.isFinite(position)) return error.NonFinite;
    if (arg.levels) |levels| {
        const entries = try stops(self, scratch, try stopLists(arg.colors, levels));
        try entries.validate();
        return entries.sample(position, space);
    }
    // Uniform stops need only two handles even for a long table in a heatmap.
    const entries = try sequence(arg.colors);
    if (entries.len() == 0) return error.InvalidStyle;
    const scaled = std.math.clamp(position, 0, 1) * @as(f64, @floatFromInt(entries.len() - 1));
    const index: usize = @intFromFloat(scaled);
    const first = try conversions.color(self, entries.get(index));
    if (index == entries.len() - 1) return first;
    return first.mix(try conversions.color(self, entries.get(index + 1)), scaled - @floor(scaled), space);
}

fn opacity(value: ?Value) !f64 {
    return numeric(value orelse return 1);
}

fn makeColor(self: *Runtime, scratch: std.mem.Allocator, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Color {
    return switch (id) {
        .rgb => .{ .r = try numeric(arg.red), .g = try numeric(arg.green), .b = try numeric(arg.blue), .a = try opacity(arg.alpha) },
        .hex => Color.hex(try conversions.string(arg.value)),
        .hsl => Color.cylindrical(.hsl, try conversions.angular(arg.hue), try numeric(arg.saturation), try numeric(arg.lightness), try opacity(arg.alpha)),
        .hsv => Color.cylindrical(.hsv, try conversions.angular(arg.hue), try numeric(arg.saturation), try numeric(arg.value), try opacity(arg.alpha)),
        .oklab => Color.oklab(try numeric(arg.lightness), try numeric(arg.a), try numeric(arg.b), try opacity(arg.alpha)),
        .oklch => Color.oklch(try numeric(arg.lightness), try numeric(arg.chroma), try conversions.angular(arg.hue), try opacity(arg.alpha)),
        .mix => blk: {
            const t = try numeric(arg.t);
            if (!(t >= 0 and t <= 1)) return error.InvalidColor;
            const first = try conversions.color(self, arg.a);
            break :blk first.mix(try conversions.color(self, arg.b), t, try spaceOf(arg.space));
        },
        .sample => sample(self, scratch, arg),
        else => comptime unreachable,
    };
}

pub fn invoke(self: *Runtime, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    var temporary: std.heap.ArenaAllocator = .init(self.gpa);
    defer temporary.deinit();
    const scratch = temporary.allocator();
    switch (id) {
        .rgb, .hex, .hsl, .hsv, .oklab, .oklch, .mix, .sample => {
            const value = try makeColor(self, scratch, id, arg);
            if (!value.valid()) return error.InvalidColor;
            return conversions.paintResult(self, .{ .color = value });
        },
        .gradient_linear => return stored(self, .{ .linear = try ramp(self, scratch, try point(arg.start), try point(arg.end), arg.colors, arg.offsets) }),
        .gradient_radial => {
            const center = try point(arg.center);
            const radius = try lengthPoints(arg.radius);
            if (!(radius > 0)) return error.InvalidRadius;
            return stored(self, .{ .radial = try ramp(self, scratch, center, .{ .x = center.x + radius, .y = center.y }, arg.colors, arg.offsets) });
        },
        .gradient_patches => {
            const adopted = try patches(self, arg);
            errdefer adopted.shared.?.release();
            return conversions.adoptGradient(self, .{ .patches = adopted });
        },
        .gradient_fan => {
            const point_values = try sequence(arg.points);
            const field_values = try sequence(arg.values);
            if (field_values.len() != point_values.len()) return error.InvalidStyle;
            const points = try scratch.alloc(g.Point, point_values.len());
            for (points, 0..) |*dest, i| dest.* = try point(point_values.get(i));
            const values = try numbers(scratch, field_values);
            return stored(self, .{ .fan = .{
                .center = try point(arg.center),
                .points = points,
                .values = values,
                .stops = try stops(self, scratch, try stopLists(arg.colors, arg.levels)),
                .tolerance = try numeric(arg.tolerance),
            } });
        },
        else => comptime unreachable,
    }
}

fn stored(self: *Runtime, gradient: DisplayList.Gradient) !Value {
    try DisplayList.validateStyle(&.{ .fill = .{ .gradient = &gradient } });
    return conversions.storeGradient(self, gradient);
}

// Keep the raw array cleanups in this scope. Once adopted, only Shared.release
// may free them, including on failure to register the gradient.
fn patches(self: *Runtime, arg: builtin.Arguments(.gradient_patches)) !DisplayList.Gradient.Patches {
    const point_values = try sequence(arg.points);
    const field_values = try sequence(arg.values);
    const lists = try stopLists(arg.colors, arg.levels);
    // Sixteen control points and field coefficients per patch.
    if (point_values.len() == 0 or point_values.len() % 16 != 0 or field_values.len() != point_values.len()) return error.InvalidStyle;
    const tolerance = try numeric(arg.tolerance);
    const margin = if (arg.margin) |given| try lengthPoints(given) else 0;
    if (!std.math.isFinite(tolerance) or !(tolerance > 0)) return error.InvalidStyle;
    if (!std.math.isFinite(margin) or !(margin >= 0)) return error.InvalidStyle;
    const target = if (self.backends.meshes) |store| store.lockedAllocator() else self.gpa;
    const points = try target.alloc([16]g.Point, point_values.len() / 16);
    errdefer target.free(points);
    for (points, 0..) |*patch, index| for (patch, index * 16..) |*dest, i| {
        const p = try point(point_values.get(i));
        if (!p.isFinite()) return error.NonFinite;
        dest.* = p;
    };
    const values = try target.alloc([16]f64, field_values.len() / 16);
    errdefer target.free(values);
    for (values, 0..) |*patch, index| for (patch, index * 16..) |*dest, i| {
        const v = try numeric(field_values.get(i));
        if (!std.math.isFinite(v)) return error.NonFinite;
        dest.* = v;
    };
    const entries = try stops(self, target, lists);
    errdefer target.free(entries.colors);
    errdefer target.free(entries.levels);
    try entries.validate();
    const raw: DisplayList.Gradient.Patches = .{
        .points = points,
        .values = values,
        .stops = entries,
        .tolerance = tolerance,
        .margin = margin,
    };
    return raw.adopt(self.gpa, self.backends.meshes);
}

fn ramp(self: *Runtime, scratch: std.mem.Allocator, start: g.Point, end: g.Point, color_list: Value, offset_list: ?Value) !DisplayList.Gradient.Ramp {
    return .{
        .start = start,
        .end = end,
        .colors = try colors(self, scratch, try sequence(color_list)),
        .offsets = if (offset_list) |given| try numbers(scratch, try sequence(given)) else &.{},
    };
}

const StopLists = struct { colors: types.List, levels: types.List };

// Check the shape before allocating a potentially large patch mesh.
fn stopLists(color_list: Value, level_list: Value) !StopLists {
    const entries = try sequence(color_list);
    const levels = try sequence(level_list);
    if (entries.len() == 0 or entries.len() != levels.len()) return error.InvalidStyle;
    return .{ .colors = entries, .levels = levels };
}

fn stops(self: *Runtime, allocator: std.mem.Allocator, lists: StopLists) !DisplayList.Gradient.Stops {
    const inks = try colors(self, allocator, lists.colors);
    errdefer allocator.free(inks);
    return .{ .colors = inks, .levels = try numbers(allocator, lists.levels) };
}

fn colors(self: *Runtime, allocator: std.mem.Allocator, values: types.List) ![]Color {
    const result = try allocator.alloc(Color, values.len());
    errdefer allocator.free(result);
    for (result, 0..) |*dest, i| dest.* = try conversions.color(self, values.get(i));
    return result;
}

fn numbers(allocator: std.mem.Allocator, values: types.List) ![]f64 {
    const result = try allocator.alloc(f64, values.len());
    errdefer allocator.free(result);
    for (result, 0..) |*dest, i| dest.* = try numeric(values.get(i));
    return result;
}

fn patchAllocationExercise(a: std.mem.Allocator, shared: bool) !void {
    var unused_library: @import("libtypst").Library = undefined;
    var meshes = DisplayList.MeshStore.init(a);
    defer meshes.deinit();
    var runtime = try Runtime.initWithBackends(a, a, .{ .typst = &unused_library, .meshes = if (shared) &meshes else null }, .{});
    defer runtime.deinit();
    const ink = try conversions.paintResult(&runtime, .{ .color = .black });
    const points: [16]Value = @splat(.{ .vec2 = .zero });
    const values: [16]Value = @splat(.{ .int = 0 });
    _ = try invoke(&runtime, .gradient_patches, .{
        .points = types.listView(&points),
        .values = types.listView(&values),
        .colors = types.listView(&.{ink}),
        .levels = types.listView(values[0..1]),
        .tolerance = .{ .number = 0.01 },
        .margin = null,
    });
}

test "patch adoption releases each array once across allocation failures" {
    for ([_]bool{ false, true }) |shared| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, patchAllocationExercise, .{shared});
    }
}
