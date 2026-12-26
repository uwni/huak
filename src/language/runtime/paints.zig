//! Builtins for colors and gradients, the paints of fills and strokes.
const std = @import("std");
const g = @import("drawing").geometry;
const DisplayList = @import("drawing").DisplayList;
const linearize = @import("drawing").style.linearize;
const types = @import("../types.zig");
const builtin = @import("../builtin.zig");
const Value = types.Value;
const Runtime = @import("../Runtime.zig");
const Machine = @import("../Machine.zig");
const ColorFunction = @import("../color/function.zig").ColorFunction(1);
const ColorFunction2 = @import("../color/function.zig").ColorFunction(2);
const conversions = @import("conversions.zig");
const scales = @import("scales.zig");
const numeric = conversions.numeric;
const sequence = conversions.sequence;
const point = conversions.point;
const lengthPoints = conversions.lengthPoints;
const Color = DisplayList.Color;
const Gradient = DisplayList.Gradient;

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
        .mix => Color.mix(try conversions.color(self, arg.a), try conversions.color(self, arg.b), try numeric(arg.t), try scales.spaceOf(arg.space)),
        .sample => scales.sample(self, arg),
        else => comptime unreachable,
    };
}

pub fn invoke(self: *Runtime, machine: ?*const Machine, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    const gradient: Gradient = switch (id) {
        .rgb, .hex, .hsl, .hsv, .oklab, .oklch, .mix, .sample => return conversions.paintResult(self, .{ .color = try makeColor(self, id, arg) }),
        .gradient_linear => .{ .linear = try ramp(self, machine, try point(arg.start), try point(arg.end), arg) },
        .gradient_radial => radial: {
            const center = try point(arg.center);
            const radius = try lengthPoints(arg.radius);
            if (!(radius > 0)) return error.InvalidRadius;
            break :radial .{ .radial = try ramp(self, machine, center, .{ .x = center.x + radius, .y = center.y }, arg) };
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

fn options(arg: anytype) !ColorFunction.Options {
    return .{
        .tolerance = if (arg.tolerance) |v| try numeric(v) else Color.tolerance,
        .allow_estimates = if (arg.allow_estimates) |v| try conversions.boolean(v) else false,
    };
}

/// Only the resulting RGB table escapes the lifetime of the captures.
/// Spatial ramps cover [0,1] exactly. Path scales retain their own units.
fn functionScale(self: *Runtime, machine: ?*const Machine, arg: anytype, bounds: [2]f64, opts: ColorFunction.Options, comptime spatial: bool) !Gradient.Scale {
    const positions = if (spatial) arg.offsets else arg.levels;
    if (positions != null or arg.space != null) {
        self.native_message = (if (spatial) "offsets" else "levels") ++ " and space describe a color list, use color.sample inside a color function";
        return error.InvalidStyle;
    }
    var scratch = std.heap.ArenaAllocator.init(self.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    var ip: usize = 0;
    const f = try ColorFunction.bind(a, self, machine orelse return error.CallbackUnavailable, arg.colors.function, .{ .low = bounds[0], .high = bounds[1] }, &ip);
    const line = try f.linearize(a, opts);
    return if (spatial) line.scale.dupeUnit(self.gpa) else line.scale.dupe(self.gpa);
}

/// Native spatial paints interpolate RGB. Lists in that space already
/// have the final storage layout and need no analysis or scratch arena.
fn ramp(self: *Runtime, machine: ?*const Machine, start: g.Point, end: g.Point, arg: anytype) !Gradient.Ramp {
    const opts = try options(arg);
    const table = if (arg.colors == .function)
        try functionScale(self, machine, arg, .{ 0, 1 }, opts, true)
    else
        try spatialTable(self, start, end, arg, opts);
    return .{ .start = start, .end = end, .colors = table.colors, .offsets = table.positions };
}

fn spatialTable(self: *Runtime, start: g.Point, end: g.Point, arg: anytype, opts: ColorFunction.Options) !Gradient.Scale {
    const space = try scales.spaceOf(arg.space);
    if (space == .rgb) {
        if (arg.tolerance != null) _ = try linearize.Proof.init(opts);
        return scales.readScale(self, self.gpa, arg.colors, arg.offsets);
    }
    const table = try scales.readScale(self, self.gpa, arg.colors, arg.offsets);
    defer table.free(self.gpa);
    const input: Gradient.Ramp = .{ .start = start, .end = end, .colors = table.colors, .offsets = table.positions };
    try input.validate();
    var line = try linearize.palette(self.gpa, table, space, null, opts);
    defer line.deinit(self.gpa);
    return line.scale.dupe(self.gpa);
}

fn pathGradient(self: *Runtime, machine: ?*const Machine, comptime id: builtin.Id, arg: builtin.Arguments(id)) !Gradient.PathGradient {
    const mapping = try coordinate(self, id, arg);
    var opts = try options(arg);
    const domain = if (id == .gradient_source) arg.domain else null;
    if (arg.colors != .function) {
        if (domain != null) return error.InvalidGradientDomain;
        return .{
            .coordinate = mapping,
            .space = try scales.spaceOf(arg.space),
            .color_tolerance = opts.tolerance,
            .scale = try scales.readScale(self, self.gpa, arg.colors, arg.levels),
        };
    }
    const bounds: [2]f64 = switch (mapping) {
        .arc_length => .{ 0, 1 },
        .source => if (domain) |v| try interval(v) else .{ 0, 1 },
        .mapped_source => |m| blk: {
            if (domain != null) return error.InvalidGradientDomain;
            break :blk .{ @min(m.to[0], m.to[1]), @max(m.to[0], m.to[1]) };
        },
    };
    opts.tolerance = Gradient.PathGradient.interpolationBudget(mapping, opts.tolerance);
    return .{
        .coordinate = mapping,
        .scale = try functionScale(self, machine, arg, bounds, opts, false),
        .color_tolerance = opts.tolerance,
    };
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
    const opts = try options(arg);
    const boundary_tolerance = if (arg.boundary_tolerance) |v| try numeric(v) else 1e-4;
    if (!std.math.isFinite(boundary_tolerance) or !(boundary_tolerance > 0)) return error.InvalidTolerance;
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
        .tolerance = opts.tolerance,
        .boundary_tolerance = boundary_tolerance,
        .allow_estimates = opts.allow_estimates,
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
    const values = try scales.numbers(self.gpa, field_values);
    errdefer self.gpa.free(values);
    return .{
        .center = try point(arg.center),
        .points = points,
        .values = values,
        .tolerance = try numeric(arg.tolerance),
        .stops = try scales.stops(self, self.gpa, try scales.stopLists(arg.colors, arg.levels)),
    };
}

// Keep the raw array cleanups in this scope. Once adopted, only Shared.release
// may free them, including on failure to register the gradient.
fn patches(self: *Runtime, arg: builtin.Arguments(.gradient_patches)) !DisplayList.Gradient.Patches {
    const point_values = try sequence(arg.points);
    const field_values = try sequence(arg.values);
    const lists = try scales.stopLists(arg.colors, arg.levels);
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
    const entries = try scales.stops(self, target, lists);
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
    _ = try invoke(&runtime, null, .gradient_source, .{ .colors = palette, .from = limits, .to = limits, .levels = limits, .space = null, .domain = null, .tolerance = null, .allow_estimates = null });
    _ = try invoke(&runtime, null, .gradient_arclength, .{ .colors = palette, .scope = null, .levels = null, .space = null, .tolerance = null, .allow_estimates = null });
    _ = try invoke(&runtime, null, .gradient_linear, .{ .start = origin, .end = x, .colors = palette, .offsets = limits, .space = null, .tolerance = null, .allow_estimates = null });
    _ = try invoke(&runtime, null, .gradient_linear, .{ .start = origin, .end = y, .colors = palette, .offsets = limits, .space = .{ .string = "oklab" }, .tolerance = null, .allow_estimates = null });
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
