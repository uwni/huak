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
const Gradient = DisplayList.Gradient;

fn spaceOf(value: ?Value) !Color.Space {
    const name = try conversions.string(value orelse return .rgb);
    return std.meta.stringToEnum(Color.Space, name) orelse error.InvalidColorSpace;
}

fn sample(self: *Runtime, arg: builtin.Arguments(.sample)) !Color {
    const space = try spaceOf(arg.space);
    const position = try Gradient.Coordinate.scalar(try numeric(arg.value));
    if (arg.levels) |levels| {
        var temporary: std.heap.ArenaAllocator = .init(self.gpa);
        defer temporary.deinit();
        const entries = try stops(self, temporary.allocator(), try stopLists(arg.colors, levels));
        try entries.validate();
        return entries.sample(position.value, space);
    }
    // Uniform stops need only two handles even for a long table in a heatmap.
    const entries = try sequence(arg.colors);
    if (entries.len() == 0) return error.InvalidStyle;
    const at = Gradient.Scale.uniformInterval(entries.len(), position);
    const first = try conversions.color(self, entries.get(at.index));
    if (at.fraction == 0) return first;
    return first.mix(try conversions.color(self, entries.get(at.index + 1)), at.fraction, space);
}

fn opacity(value: ?Value) !f64 {
    return numeric(value orelse return 1);
}

fn makeColor(self: *Runtime, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Color {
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
        .sample => sample(self, arg),
        else => comptime unreachable,
    };
}

pub fn invoke(self: *Runtime, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    const gradient: Gradient = switch (id) {
        .rgb, .hex, .hsl, .hsv, .oklab, .oklch, .mix, .sample => {
            const value = try makeColor(self, id, arg);
            if (!value.valid()) return error.InvalidColor;
            return conversions.paintResult(self, .{ .color = value });
        },
        .gradient_linear => .{ .linear = try ramp(self, try point(arg.start), try point(arg.end), arg.colors, arg.offsets) },
        .gradient_radial => radial: {
            const center = try point(arg.center);
            const radius = try lengthPoints(arg.radius);
            if (!(radius > 0)) return error.InvalidRadius;
            break :radial .{ .radial = try ramp(self, center, .{ .x = center.x + radius, .y = center.y }, arg.colors, arg.offsets) };
        },
        .gradient_arclength, .gradient_source => .{ .path = .{
            .coordinate = try coordinate(self, id, arg),
            .space = try spaceOf(arg.space),
            .scale = try scale(self, arg.colors, arg.levels),
        } },
        .gradient_patches => {
            // Large patch arrays are validated while decoding into shared storage.
            const adopted = try patches(self, arg);
            errdefer adopted.shared.?.release();
            return conversions.adoptGradient(self, .{ .patches = adopted });
        },
        .gradient_fan => .{ .fan = try fan(self, arg) },
        else => comptime unreachable,
    };
    // The constructor owns its arrays until the runtime accepts them. Only
    // a fill or a pen knows which coordinates it can supply to this paint.
    errdefer gradient.deinit(self.gpa);
    try gradient.validate();
    return conversions.adoptGradient(self, gradient);
}

fn coordinate(self: *Runtime, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Gradient.PathGradient.Mapping {
    if (id == .gradient_arclength) {
        const name = try conversions.string(arg.scope orelse return .{ .arc_length = .path });
        const scope = std.meta.stringToEnum(Gradient.Coordinate.Scope, name) orelse {
            self.native_message = "arclength scope must be 'path' or 'contour'";
            return error.InvalidGradientScope;
        };
        return .{ .arc_length = scope };
    }
    if (arg.from == null and arg.to == null) return .source;
    if (arg.from == null or arg.to == null) {
        self.native_message = "source gradient requires both from and to for a parameter mapping";
        return error.InvalidGradientDomain;
    }
    return .{ .mapped_source = .{ .from = try interval(arg.from.?), .to = try interval(arg.to.?) } };
}

fn interval(value: Value) ![2]f64 {
    const list = try sequence(value);
    if (list.len() != 2) return error.InvalidGradientDomain;
    return .{ try numeric(list.get(0)), try numeric(list.get(1)) };
}

fn fan(self: *Runtime, arg: builtin.Arguments(.gradient_fan)) !Gradient.Conic {
    const point_values = try sequence(arg.points);
    const field_values = try sequence(arg.values);
    if (field_values.len() != point_values.len()) return error.InvalidStyle;
    const points = try self.gpa.alloc(g.Point, point_values.len());
    errdefer self.gpa.free(points);
    for (points, 0..) |*dest, i| dest.* = try point(point_values.get(i));
    const values = try numbers(self.gpa, field_values);
    errdefer self.gpa.free(values);
    return .{
        .center = try point(arg.center),
        .points = points,
        .values = values,
        .tolerance = try numeric(arg.tolerance),
        .stops = try stops(self, self.gpa, try stopLists(arg.colors, arg.levels)),
    };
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

fn scale(self: *Runtime, color_list: Value, positions: ?Value) !Gradient.Scale {
    if (positions) |given| return (try stops(self, self.gpa, try stopLists(color_list, given))).scale();
    return .{ .colors = try colors(self, self.gpa, try sequence(color_list)) };
}

fn ramp(self: *Runtime, start: g.Point, end: g.Point, color_list: Value, offsets: ?Value) !Gradient.Ramp {
    const table = try scale(self, color_list, offsets);
    return .{ .start = start, .end = end, .colors = table.colors, .offsets = table.positions };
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

fn gradientAllocationExercise(a: std.mem.Allocator, shared: bool) !void {
    var unused_library: @import("libtypst").Library = undefined;
    var meshes = DisplayList.MeshStore.init(a);
    defer meshes.deinit();
    var runtime = try Runtime.initWithBackends(a, a, .{ .typst = &unused_library, .meshes = if (shared) &meshes else null }, .{});
    defer runtime.deinit();
    const ink = try conversions.paintResult(&runtime, .{ .color = .black });
    const palette = types.listView(&.{ ink, ink });
    const limits = types.listView(&.{ .{ .int = 0 }, .{ .int = 1 } });
    const origin: Value = .{ .vec2 = .zero };
    const x: Value = .{ .vec2 = .{ .x = 1, .y = 0 } };
    const y: Value = .{ .vec2 = .{ .x = 0, .y = 1 } };
    _ = try invoke(&runtime, .gradient_source, .{ .colors = palette, .from = limits, .to = limits, .levels = limits, .space = null });
    _ = try invoke(&runtime, .gradient_arclength, .{ .colors = palette, .scope = null, .levels = null, .space = null });
    _ = try invoke(&runtime, .gradient_linear, .{ .start = origin, .end = x, .colors = palette, .offsets = limits });
    _ = try invoke(&runtime, .gradient_fan, .{ .center = origin, .points = types.listView(&.{ x, y }), .values = limits, .colors = palette, .levels = limits, .tolerance = .{ .number = 0.01 } });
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

test "gradient adoption releases each array once across allocation failures" {
    for ([_]bool{ false, true }) |shared| {
        try std.testing.checkAllAllocationFailures(std.testing.allocator, gradientAllocationExercise, .{shared});
    }
}
