//! Builtins for colors and gradients, the paints of fills and strokes.
const std = @import("std");
const g = @import("../../drawing/geometry.zig");
const DisplayList = @import("../../drawing/DisplayList.zig");
const types = @import("../types.zig");
const builtin = @import("../builtin.zig");
const Value = types.Value;
const Runtime = @import("../Runtime.zig");
const Machine = @import("../Machine.zig");
const ColorFunction = @import("../color_function.zig").ColorFunction(1);
const ColorFunction2 = @import("../color_function.zig").ColorFunction(2);
const conversions = @import("conversions.zig");
const numeric = conversions.numeric;
const sequence = conversions.sequence;
const point = conversions.point;
const lengthPoints = conversions.lengthPoints;
const Color = DisplayList.Color;
const Gradient = DisplayList.Gradient;

pub fn spaceOf(value: ?Value) !Color.Space {
    const name = try conversions.string(value orelse return .rgb);
    return std.meta.stringToEnum(Color.Space, name) orelse error.InvalidColorSpace;
}

/// A prepared gradient already owns its coordinate, levels and color space.
pub fn sampledGradient(self: *Runtime, value: Value, has_options: bool) !?*const Gradient.PathGradient {
    if (value != .handle or value.handle.kind != .gradient) return null;
    if (has_options) return error.InvalidStyle;
    return (try conversions.paint(self, value)).pathGradient() orelse error.InvalidStyle;
}

fn sample(self: *Runtime, arg: builtin.Arguments(.sample)) !Color {
    const space = try spaceOf(arg.space);
    const position = try Gradient.Coordinate.scalar(try numeric(arg.value));
    if (try sampledGradient(self, arg.colors, arg.levels != null or arg.space != null)) |ink| {
        return ink.scale.sample(try ink.coordinate.apply(position), ink.space);
    }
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
        .rgb => Color.make(.rgb, .{ try numeric(arg.red), try numeric(arg.green), try numeric(arg.blue), try opacity(arg.alpha) }),
        .hex => Color.hex(try conversions.string(arg.value)),
        .hsl => Color.make(.hsl, .{ try conversions.angular(arg.hue), try numeric(arg.saturation), try numeric(arg.lightness), try opacity(arg.alpha) }),
        .hsv => Color.make(.hsv, .{ try conversions.angular(arg.hue), try numeric(arg.saturation), try numeric(arg.value), try opacity(arg.alpha) }),
        .oklab => Color.make(.oklab, .{ try numeric(arg.lightness), try numeric(arg.a), try numeric(arg.b), try opacity(arg.alpha) }),
        .oklch => Color.make(.oklch, .{ try numeric(arg.lightness), try numeric(arg.chroma), try conversions.angular(arg.hue), try opacity(arg.alpha) }),
        .mix => Color.mix(try conversions.color(self, arg.a), try conversions.color(self, arg.b), try numeric(arg.t), try spaceOf(arg.space)),
        .sample => sample(self, arg),
        else => comptime unreachable,
    };
}

pub fn invoke(self: *Runtime, machine: ?*const Machine, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    const gradient: Gradient = switch (id) {
        .rgb, .hex, .hsl, .hsv, .oklab, .oklch, .mix, .sample => return conversions.paintResult(self, .{ .color = try makeColor(self, id, arg) }),
        .gradient_linear => .{ .linear = try ramp(self, try point(arg.start), try point(arg.end), arg.colors, arg.offsets) },
        .gradient_radial => radial: {
            const center = try point(arg.center);
            const radius = try lengthPoints(arg.radius);
            if (!(radius > 0)) return error.InvalidRadius;
            break :radial .{ .radial = try ramp(self, center, .{ .x = center.x + radius, .y = center.y }, arg.colors, arg.offsets) };
        },
        .gradient_arclength, .gradient_source => .{ .path = try pathGradient(self, machine, id, arg) },
        .gradient_patches => {
            // Large patch arrays are validated while decoding into shared storage.
            const adopted = try patches(self, arg);
            errdefer adopted.shared.?.release();
            return conversions.adoptGradient(self, .{ .patches = adopted });
        },
        .gradient_fan => .{ .fan = try fan(self, arg) },
        .gradient_field => {
            const adopted = try fieldGradient(self, machine, arg);
            errdefer adopted.deinit(self.gpa);
            return conversions.adoptGradient(self, adopted);
        },
        else => comptime unreachable,
    };
    // The constructor owns its arrays until the runtime accepts them. Only
    // a fill or a pen knows which coordinates it can supply to this paint.
    errdefer gradient.deinit(self.gpa);
    try gradient.validate();
    return conversions.adoptGradient(self, gradient);
}

/// Tables already own an interpolant. A symbolic function is certified
/// once, while its captures are available. Only its RGB scale escapes.
fn pathGradient(self: *Runtime, machine: ?*const Machine, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Gradient.PathGradient {
    const mapping = try coordinate(self, id, arg);
    const tolerance = if (arg.tolerance) |v| try numeric(v) else Color.tolerance;
    const domain = if (id == .gradient_source) arg.domain else null;
    if (arg.colors != .function) {
        if (domain != null) return error.InvalidGradientDomain;
        return .{
            .coordinate = mapping,
            .space = try spaceOf(arg.space),
            .color_tolerance = tolerance,
            .scale = try readScale(self, self.gpa, arg.colors, arg.levels),
        };
    }
    if (arg.levels != null or arg.space != null) {
        self.native_message = "levels and space describe a color list, use color.sample inside a color function";
        return error.InvalidStyle;
    }
    const bounds: [2]f64 = switch (mapping) {
        .arc_length => .{ 0, 1 },
        .source => if (domain) |v| try interval(v) else .{ 0, 1 },
        .mapped_source => |m| blk: {
            if (domain != null) return error.InvalidGradientDomain;
            break :blk .{ @min(m.to[0], m.to[1]), @max(m.to[0], m.to[1]) };
        },
    };
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ip: usize = 0;
    const f = try ColorFunction.bind(a, self, machine orelse return error.CallbackUnavailable, arg.colors.function, .{ .low = bounds[0], .high = bounds[1] }, &ip);
    const budget = Gradient.PathGradient.interpolationBudget(mapping, tolerance);
    const line = try f.linearize(a, .{ .tolerance = budget });
    return .{ .coordinate = mapping, .scale = try line.scale.dupe(self.gpa), .color_tolerance = budget };
}

/// Evaluates a 2D symbolic color function on its declared parameter rectangle
/// and maps the certified patches (or clipped smooth pieces) affinely onto
/// `[start, end]` in local drawing coordinates.
fn fieldGradient(self: *Runtime, machine: ?*const Machine, arg: builtin.Arguments(.gradient_field)) !Gradient {
    if (arg.colors != .function) return error.TypeMismatch;
    const start = try point(arg.start);
    const end = try point(arg.end);
    if (!start.isFinite() or !end.isFinite()) return error.NonFinite;
    if (start.x == end.x or start.y == end.y) return error.InvalidStyle;
    const x_span = if (arg.x) |v| try interval(v) else .{ 0, 1 };
    const y_span = if (arg.y) |v| try interval(v) else .{ 0, 1 };
    for ([_][2]f64{ x_span, y_span }) |span| {
        if (!std.math.isFinite(span[0]) or !std.math.isFinite(span[1]) or span[0] == span[1]) {
            return error.InvalidGradientDomain;
        }
    }
    const tolerance = if (arg.tolerance) |v| try numeric(v) else Color.tolerance;
    const boundary_tolerance = if (arg.boundary_tolerance) |v| try numeric(v) else 1e-4;
    if (!std.math.isFinite(boundary_tolerance) or !(boundary_tolerance > 0)) return error.InvalidTolerance;
    const allow_estimates = if (arg.allow_estimates) |v| try conversions.boolean(v) else false;
    const sx = (end.x - start.x) / (x_span[1] - x_span[0]);
    const sy = (end.y - start.y) / (y_span[1] - y_span[0]);
    const param_to_world: g.Transform = .{
        .a = sx,
        .d = sy,
        .e = start.x - sx * x_span[0],
        .f = start.y - sy * y_span[0],
    };
    if (!param_to_world.isFinite()) return error.NonFinite;

    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ip: usize = 0;
    const domain: ColorFunction2.Domain = .{
        .{ .low = @min(x_span[0], x_span[1]), .high = @max(x_span[0], x_span[1]) },
        .{ .low = @min(y_span[0], y_span[1]), .high = @max(y_span[0], y_span[1]) },
    };
    const f = try ColorFunction2.bind(a, self, machine orelse return error.CallbackUnavailable, arg.colors.function, domain, &ip);
    const linearized = try f.linearize(a, .{
        .tolerance = tolerance,
        .boundary_tolerance = boundary_tolerance,
        .allow_estimates = allow_estimates,
    });
    return Gradient.ColorField.fromLinearization(self.gpa, self.backends.meshes, &linearized, param_to_world);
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

pub fn readScale(self: *Runtime, allocator: std.mem.Allocator, color_list: Value, positions: ?Value) !Gradient.Scale {
    if (positions) |given| return (try stops(self, allocator, try stopLists(color_list, given))).scale();
    return .{ .colors = try colors(self, allocator, try sequence(color_list)) };
}

fn ramp(self: *Runtime, start: g.Point, end: g.Point, color_list: Value, offsets: ?Value) !Gradient.Ramp {
    const table = try readScale(self, self.gpa, color_list, offsets);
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
    _ = try invoke(&runtime, null, .gradient_source, .{ .colors = palette, .from = limits, .to = limits, .levels = limits, .space = null, .domain = null, .tolerance = null });
    _ = try invoke(&runtime, null, .gradient_arclength, .{ .colors = palette, .scope = null, .levels = null, .space = null, .tolerance = null });
    _ = try invoke(&runtime, null, .gradient_linear, .{ .start = origin, .end = x, .colors = palette, .offsets = limits });
    _ = try invoke(&runtime, null, .gradient_fan, .{ .center = origin, .points = types.listView(&.{ x, y }), .values = limits, .colors = palette, .levels = limits, .tolerance = .{ .number = 0.01 } });
    const points: [16]Value = @splat(.{ .vec2 = .zero });
    const values: [16]Value = @splat(.{ .int = 0 });
    _ = try invoke(&runtime, null, .gradient_patches, .{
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
