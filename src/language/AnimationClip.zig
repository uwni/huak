//! Unplaced DSL animation clip values and keyframe/value parsing. A Clip owns
//! its keyframe and path slices independently until committed to a picture's
//! `AnimationState`.
const std = @import("std");
const core = @import("../animation/root.zig");
const geometry = @import("../drawing/geometry.zig");
const DisplayList = @import("../drawing/DisplayList.zig");
const Path = @import("../drawing/path/Path.zig");
const types = @import("types.zig");
const Value = types.Value;
const units = @import("../drawing/units.zig");
const Runtime = @import("Runtime.zig");
const conversions = @import("runtime/conversions.zig");

const AnimationClip = @This();

pub const TargetValue = union(enum) {
    translate: geometry.Point,
    rotate: struct { center: ?geometry.Point = null, angle: f64 },
    scale: geometry.Point,
    opacity: f64,
    fill: DisplayList.Color,
    stroke: DisplayList.Color,
    stroke_width: f64,
    path: Path.View,

    pub fn propertyTag(self: TargetValue) std.meta.Tag(core.Property) {
        return switch (self) {
            inline else => |_, tag| @field(std.meta.Tag(core.Property), @tagName(tag)),
        };
    }
};

pub const ClipSpec = union(enum) {
    keys: core.Property,
    to: TargetValue,

    pub fn propertyTag(self: ClipSpec) std.meta.Tag(core.Property) {
        return switch (self) {
            .keys => |prop| std.meta.activeTag(prop),
            .to => |val| val.propertyTag(),
        };
    }
};

pub const MotionOptions = struct {
    easing: core.Easing = .linear,
    phase: f64 = 0,
    repeat: bool = false,
    smil: bool = false,
    fallback: core.Fallback = .start,
};

pub const Options = struct {
    from: ?Value = null,
    easing: core.Easing = .linear,
    center: ?geometry.Point = null,
    phase: f64 = 0,
    repeat: bool = false,
    smil: bool = false,
    fallback: core.Fallback = .start,
};

target: types.Object,
spec: ClipSpec,
timing: core.Timing = .{},
easing: core.Easing = .linear,
smil: bool = false,
fallback: core.Fallback = .start,

pub fn propertyTag(self: *const AnimationClip) std.meta.Tag(core.Property) {
    return self.spec.propertyTag();
}

pub fn deinit(self: *AnimationClip, allocator: std.mem.Allocator) void {
    switch (self.spec) {
        .keys => |prop| freeProperty(allocator, prop),
        .to => |val| if (val == .path) val.path.free(allocator),
    }
    self.* = undefined;
}

pub fn clone(self: *const AnimationClip, allocator: std.mem.Allocator) !AnimationClip {
    var copy = self.*;
    copy.spec = switch (self.spec) {
        .keys => |prop| .{ .keys = try dupeProperty(allocator, prop) },
        .to => |val| .{ .to = switch (val) {
            .path => |segments| .{ .path = try segments.dupe(allocator) },
            else => val,
        } },
    };
    return copy;
}

pub fn parseAnimate(
    allocator: std.mem.Allocator,
    target: types.Object,
    property: []const u8,
    value: Value,
    duration_seconds: f64,
    options: Options,
    runtime: ?*Runtime,
) !AnimationClip {
    const name = std.meta.stringToEnum(std.meta.Tag(core.Property), property) orelse return error.UnknownAnimationProperty;
    if (name == .motion) return error.UseMotionBuiltin;
    if (options.center != null and name != .rotate) return error.InvalidArguments;
    const timing: core.Timing = .{
        .duration_seconds = duration_seconds,
        .repeat = options.repeat,
        .phase = options.phase,
    };
    try timing.validateForClip(name);
    const instant = timing.duration_seconds == 0;
    try options.easing.validateFor(instant);
    if (options.center) |c| if (!c.isFinite()) return error.NonFinite;

    const spec: ClipSpec = if (types.sequence(value)) |keys| blk: {
        if (instant or options.from != null) return error.InvalidArguments;
        const center = options.center orelse geometry.Point.zero;
        const prop: core.Property = switch (name) {
            .translate => .{ .translate = try parseKeys(allocator, geometry.Point, keys, runtime, .distance) },
            .scale => .{ .scale = try parseKeys(allocator, geometry.Point, keys, runtime, .scalar) },
            .rotate => .{ .rotate = .{ .center = center, .keys = try parseKeys(allocator, f64, keys, runtime, .rotation) } },
            .opacity => .{ .opacity = try parseKeys(allocator, f64, keys, runtime, .scalar) },
            .stroke_width => .{ .stroke_width = try parseKeys(allocator, f64, keys, runtime, .distance) },
            .fill => .{ .fill = try parseKeys(allocator, DisplayList.Color, keys, runtime, .scalar) },
            .stroke => .{ .stroke = try parseKeys(allocator, DisplayList.Color, keys, runtime, .scalar) },
            .path => .{ .path = try parseKeys(allocator, Path.View, keys, runtime, .scalar) },
            .motion => unreachable,
        };
        errdefer freeProperty(allocator, prop);
        try prop.validate(false);
        break :blk .{ .keys = prop };
    } else if (options.from) |start_raw| blk: {
        if (instant) return error.InvalidArguments;
        const center = options.center orelse geometry.Point.zero;
        const start = try parseTargetValue(allocator, name, start_raw, center, runtime);
        const finish = parseTargetValue(allocator, name, value, center, runtime) catch |err| {
            if (start == .path) start.path.free(allocator);
            return err;
        };
        const prop = buildRangeProperty(allocator, start, finish) catch |err| {
            if (start == .path) start.path.free(allocator);
            if (finish == .path) finish.path.free(allocator);
            return err;
        };
        errdefer freeProperty(allocator, prop);
        try prop.validate(false);
        break :blk .{ .keys = prop };
    } else .{ .to = try parseTargetValue(allocator, name, value, options.center, runtime) };
    return .{
        .target = target,
        .spec = spec,
        .timing = timing,
        .easing = options.easing,
        .smil = options.smil,
        .fallback = options.fallback,
    };
}

fn parseTargetValue(
    allocator: std.mem.Allocator,
    name: std.meta.Tag(core.Property),
    value: Value,
    center: ?geometry.Point,
    runtime: ?*Runtime,
) !TargetValue {
    return switch (name) {
        .translate => .{ .translate = try parsePointValue(value, .distance) },
        .scale => .{ .scale = try parsePointValue(value, .scalar) },
        .rotate => .{ .rotate = .{ .center = center, .angle = try parseScalarValue(value, .rotation) } },
        .opacity => blk: {
            const v = try finiteNumeric(value);
            try core.validateOpacity(v);
            break :blk .{ .opacity = v };
        },
        .stroke_width => blk: {
            const v = try parseScalarValue(value, .distance);
            try core.validateWidth(v);
            break :blk .{ .stroke_width = v };
        },
        .fill => .{ .fill = try parseColorValue(value, runtime) },
        .stroke => .{ .stroke = try parseColorValue(value, runtime) },
        .path => blk: {
            const segments = try parsePathValue(allocator, value, runtime);
            errdefer segments.free(allocator);
            try Path.validateSegments(segments, false);
            break :blk .{ .path = segments };
        },
        .motion => unreachable,
    };
}

/// Build a two-key `[0 => start, 1 => finish]` property from matching target
/// values. Path endpoint slices are stored without re-copying.
pub fn buildRangeProperty(allocator: std.mem.Allocator, start: TargetValue, finish: TargetValue) !core.Property {
    return switch (start) {
        inline .translate, .scale, .opacity, .fill, .stroke, .stroke_width, .path => |s, tag| @unionInit(
            core.Property,
            @tagName(tag),
            try allocator.dupe(core.Key(@TypeOf(s)), &.{
                .{ .time = 0, .value = s },
                .{ .time = 1, .value = @field(finish, @tagName(tag)) },
            }),
        ),
        .rotate => |s| .{ .rotate = .{
            .center = s.center orelse .zero,
            .keys = try allocator.dupe(core.ScalarKey, &.{
                .{ .time = 0, .value = s.angle },
                .{ .time = 1, .value = finish.rotate.angle },
            }),
        } },
    };
}

pub fn parseMotion(
    allocator: std.mem.Allocator,
    target: types.Object,
    curve: Value,
    duration_seconds: f64,
    keys_opt: ?types.List,
    rotate: []const u8,
    options: MotionOptions,
    runtime: ?*Runtime,
) !AnimationClip {
    const rotation = std.meta.stringToEnum(@FieldType(core.Motion, "rotate"), rotate) orelse return error.UnknownMotionRotation;
    const timing: core.Timing = .{
        .duration_seconds = duration_seconds,
        .repeat = options.repeat,
        .phase = options.phase,
    };
    try timing.validateForClip(.motion);
    try options.easing.validateFor(false);
    const segments = try parsePathValue(allocator, curve, runtime);
    errdefer segments.free(allocator);
    const keys = if (keys_opt) |raw|
        try parseKeys(allocator, f64, raw, runtime, .scalar)
    else
        try allocator.dupe(core.ScalarKey, &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } });
    errdefer allocator.free(keys);
    const prop: core.Property = .{ .motion = .{ .path = segments, .rotate = rotation, .keys = keys } };
    try prop.validate(false);
    return .{
        .target = target,
        .spec = .{ .keys = prop },
        .timing = timing,
        .easing = options.easing,
        .smil = options.smil,
        .fallback = options.fallback,
    };
}

/// "linear", "discrete", or the four control values [x1, y1, x2, y2] of one
/// cubic easing curve shared by every key interval.
pub fn parseEasing(value: Value) !core.Easing {
    if (value == .string) {
        if (std.mem.eql(u8, value.string, "linear")) return .linear;
        if (std.mem.eql(u8, value.string, "discrete")) return .discrete;
        return error.UnknownAnimationEasing;
    }
    const controls = types.sequence(value) orelse return error.UnknownAnimationEasing;
    if (controls.len() != 4) return error.InvalidEasing;
    var spline: [4]f64 = undefined;
    for (&spline, 0..) |*component, i| component.* = try finiteNumeric(controls.get(i));
    const curve: core.Easing = .{ .spline = .{ .x1 = spline[0], .y1 = spline[1], .x2 = spline[2], .y2 = spline[3] } };
    try curve.validate();
    return curve;
}

pub fn dupeProperty(allocator: std.mem.Allocator, prop: core.Property) !core.Property {
    return switch (prop) {
        inline .translate, .scale, .opacity, .fill, .stroke, .stroke_width => |k, tag| @unionInit(
            core.Property,
            @tagName(tag),
            try allocator.dupe(std.meta.Elem(@TypeOf(k)), k),
        ),
        .rotate => |r| .{ .rotate = .{ .center = r.center, .keys = try allocator.dupe(core.ScalarKey, r.keys) } },
        .path => |keys| blk: {
            const out = try allocator.alloc(core.PathKey, keys.len);
            var copied: usize = 0;
            errdefer {
                for (out[0..copied]) |item| item.value.free(allocator);
                allocator.free(out);
            }
            for (keys, out) |item, *dst| {
                dst.* = .{ .time = item.time, .value = try item.value.dupe(allocator) };
                copied += 1;
            }
            break :blk .{ .path = out };
        },
        .motion => |m| blk: {
            const path_copy = try m.path.dupe(allocator);
            errdefer path_copy.free(allocator);
            const keys_copy = try allocator.dupe(core.ScalarKey, m.keys);
            break :blk .{ .motion = .{ .path = path_copy, .rotate = m.rotate, .keys = keys_copy } };
        },
    };
}

pub fn freeProperty(allocator: std.mem.Allocator, prop: core.Property) void {
    switch (prop) {
        inline .translate, .scale, .opacity, .fill, .stroke, .stroke_width => |k| allocator.free(k),
        .rotate => |r| allocator.free(r.keys),
        .path => |keys| {
            for (keys) |item| item.value.free(allocator);
            allocator.free(keys);
        },
        .motion => |m| {
            m.path.free(allocator);
            allocator.free(m.keys);
        },
    }
}

fn parsePointValue(raw: Value, comptime dimension: units.Dimension) !geometry.Point {
    if (dimension.eql(.distance)) return conversions.point(raw);
    if (raw != .vec2) return error.TypeMismatch;
    if (!raw.vec2.dimension.eql(.scalar)) return error.DimensionMismatch;
    if (!raw.vec2.isFinite()) return error.NonFinite;
    return .{ .x = raw.vec2.x, .y = raw.vec2.y };
}

fn parseColorValue(raw: Value, runtime: ?*Runtime) !DisplayList.Color {
    const rt = runtime orelse return error.TypeMismatch;
    const c = try conversions.color(rt, raw);
    if (!c.valid()) return error.InvalidColor;
    return c;
}

fn parsePathValue(allocator: std.mem.Allocator, raw: Value, runtime: ?*Runtime) !Path.View {
    const rt = runtime orelse return error.TypeMismatch;
    return (try rt.path(raw)).segments.view().dupe(allocator);
}

fn parseKeys(allocator: std.mem.Allocator, comptime T: type, input: types.List, runtime: ?*Runtime, comptime dimension: units.Dimension) ![]const core.Key(T) {
    const result = try allocator.alloc(core.Key(T), input.len());
    var built: usize = 0;
    errdefer {
        if (T == Path.View) {
            for (result[0..built]) |item| item.value.free(allocator);
        }
        allocator.free(result);
    }
    for (result, 0..) |*key, i| {
        const values = types.sequence(input.get(i)) orelse return error.InvalidAnimationKey;
        if (values.len() != 2) return error.InvalidAnimationKey;
        const time = try finiteNumeric(values.get(0));
        const raw = values.get(1);
        const value: T = if (T == f64)
            try parseScalarValue(raw, dimension)
        else if (T == geometry.Point)
            try parsePointValue(raw, dimension)
        else if (T == DisplayList.Color)
            try parseColorValue(raw, runtime)
        else if (T == Path.View)
            try parsePathValue(allocator, raw, runtime)
        else
            @compileError("unsupported animation key type");
        key.* = .{ .time = time, .value = value };
        built += 1;
    }
    return result;
}

fn finiteNumeric(value: Value) !f64 {
    const result = try conversions.numeric(value);
    if (!std.math.isFinite(result)) return error.NonFinite;
    return result;
}

fn parseScalarValue(value: Value, comptime dimension: units.Dimension) !f64 {
    const result = if (dimension.eql(.distance))
        try conversions.lengthPoints(value)
    else if (dimension.eql(.rotation))
        try conversions.angular(value)
    else
        try conversions.numeric(value);
    if (!std.math.isFinite(result)) return error.NonFinite;
    return result;
}
