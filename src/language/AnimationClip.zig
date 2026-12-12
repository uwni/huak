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

const AnimationClip = @This();

pub const TargetValue = union(enum) {
    translate: geometry.Point,
    rotate: struct { center: geometry.Point = .zero, angle: f64 },
    scale: geometry.Point,
    opacity: f64,
    fill: DisplayList.Color,
    stroke: DisplayList.Color,
    stroke_width: f64,
    path: []const Path.Segment,

    pub fn propertyTag(self: TargetValue) std.meta.Tag(core.Property) {
        return switch (self) {
            .translate => .translate,
            .rotate => .rotate,
            .scale => .scale,
            .opacity => .opacity,
            .fill => .fill,
            .stroke => .stroke,
            .stroke_width => .stroke_width,
            .path => .path,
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

pub const Options = struct {
    from: ?Value = null,
    easing: core.Easing = .linear,
    center: ?geometry.Point = null,
    phase: f64 = 0,
    repeat: bool = false,
    smil: bool = false,
};

target: types.Object,
spec: ClipSpec,
timing: core.Timing = .{},
easing: core.Easing = .linear,
smil: bool = false,

pub fn propertyTag(self: *const AnimationClip) std.meta.Tag(core.Property) {
    return self.spec.propertyTag();
}

pub fn deinit(self: *AnimationClip, allocator: std.mem.Allocator) void {
    switch (self.spec) {
        .keys => |prop| freeProperty(allocator, prop),
        .to => |val| if (val == .path) allocator.free(val.path),
    }
    self.* = undefined;
}

pub fn clone(self: *const AnimationClip, allocator: std.mem.Allocator) !AnimationClip {
    var copy = self.*;
    copy.spec = switch (self.spec) {
        .keys => |prop| .{ .keys = try dupeProperty(allocator, prop) },
        .to => |val| .{ .to = switch (val) {
            .path => |segments| .{ .path = try allocator.dupe(Path.Segment, segments) },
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
    resolver: anytype,
) !AnimationClip {
    const name = std.meta.stringToEnum(std.meta.Tag(core.Property), property) orelse return error.UnknownAnimationProperty;
    if (name == .motion) return error.UseMotionBuiltin;
    if (options.center != null and name != .rotate) return error.InvalidArguments;
    const timing: core.Timing = .{
        .duration_seconds = duration_seconds,
        .repeat = options.repeat,
        .phase = options.phase,
    };
    try timing.validate();
    if (timing.duration_seconds == 0 and !core.Property.supportsInstant(name)) return error.InvalidTiming;
    try options.easing.validate();
    const center = options.center orelse geometry.Point.zero;
    if (!center.isFinite()) return error.NonFinite;

    const spec: ClipSpec = if (types.sequence(value)) |keys| blk: {
        if (options.from != null) return error.InvalidArguments;
        const prop: core.Property = switch (name) {
            .translate => .{ .translate = try parseKeys(allocator, geometry.Point, keys, resolver, .distance) },
            .scale => .{ .scale = try parseKeys(allocator, geometry.Point, keys, resolver, .scalar) },
            .rotate => .{ .rotate = .{ .center = center, .keys = try parseKeys(allocator, f64, keys, resolver, .rotation) } },
            .opacity => .{ .opacity = try parseKeys(allocator, f64, keys, resolver, .scalar) },
            .stroke_width => .{ .stroke_width = try parseKeys(allocator, f64, keys, resolver, .distance) },
            .fill => .{ .fill = try parseKeys(allocator, DisplayList.Color, keys, resolver, .scalar) },
            .stroke => .{ .stroke = try parseKeys(allocator, DisplayList.Color, keys, resolver, .scalar) },
            .path => .{ .path = try parseKeys(allocator, []const Path.Segment, keys, resolver, .scalar) },
            .motion => unreachable,
        };
        errdefer freeProperty(allocator, prop);
        try prop.validate();
        break :blk .{ .keys = prop };
    } else if (options.from) |start_raw| blk: {
        var owns_endpoints = true;
        const start = try parseTargetValue(allocator, name, start_raw, center, resolver);
        errdefer if (owns_endpoints and start == .path) allocator.free(start.path);
        const finish = try parseTargetValue(allocator, name, value, center, resolver);
        errdefer if (owns_endpoints and finish == .path) allocator.free(finish.path);
        const prop = try buildRangeProperty(allocator, start, finish);
        owns_endpoints = false;
        errdefer freeProperty(allocator, prop);
        try prop.validate();
        break :blk .{ .keys = prop };
    } else .{ .to = try parseTargetValue(allocator, name, value, center, resolver) };
    return .{
        .target = target,
        .spec = spec,
        .timing = timing,
        .easing = options.easing,
        .smil = options.smil,
    };
}

fn parseTargetValue(
    allocator: std.mem.Allocator,
    name: std.meta.Tag(core.Property),
    value: Value,
    center: geometry.Point,
    resolver: anytype,
) !TargetValue {
    return switch (name) {
        .translate => .{ .translate = try parsePointValue(value, .distance) },
        .scale => .{ .scale = try parsePointValue(value, .scalar) },
        .rotate => .{ .rotate = .{ .center = center, .angle = try dimensioned(value, .rotation) } },
        .opacity => blk: {
            const v = try numeric(value);
            try core.validateOpacity(v);
            break :blk .{ .opacity = v };
        },
        .stroke_width => blk: {
            const v = try dimensioned(value, .distance);
            try core.validateWidth(v);
            break :blk .{ .stroke_width = v };
        },
        .fill => .{ .fill = try parseColorValue(value, resolver) },
        .stroke => .{ .stroke = try parseColorValue(value, resolver) },
        .path => blk: {
            const segments = try parsePathValue(allocator, value, resolver);
            errdefer allocator.free(segments);
            try core.validatePath(segments);
            break :blk .{ .path = segments };
        },
        .motion => unreachable,
    };
}

fn buildRangeProperty(allocator: std.mem.Allocator, start: TargetValue, finish: TargetValue) !core.Property {
    return switch (start) {
        .translate => |s| .{ .translate = try allocator.dupe(core.PointKey, &.{ .{ .time = 0, .value = s }, .{ .time = 1, .value = finish.translate } }) },
        .scale => |s| .{ .scale = try allocator.dupe(core.PointKey, &.{ .{ .time = 0, .value = s }, .{ .time = 1, .value = finish.scale } }) },
        .rotate => |s| .{ .rotate = .{ .center = s.center, .keys = try allocator.dupe(core.ScalarKey, &.{ .{ .time = 0, .value = s.angle }, .{ .time = 1, .value = finish.rotate.angle } }) } },
        .opacity => |s| .{ .opacity = try allocator.dupe(core.ScalarKey, &.{ .{ .time = 0, .value = s }, .{ .time = 1, .value = finish.opacity } }) },
        .stroke_width => |s| .{ .stroke_width = try allocator.dupe(core.ScalarKey, &.{ .{ .time = 0, .value = s }, .{ .time = 1, .value = finish.stroke_width } }) },
        .fill => |s| .{ .fill = try allocator.dupe(core.ColorKey, &.{ .{ .time = 0, .value = s }, .{ .time = 1, .value = finish.fill } }) },
        .stroke => |s| .{ .stroke = try allocator.dupe(core.ColorKey, &.{ .{ .time = 0, .value = s }, .{ .time = 1, .value = finish.stroke } }) },
        .path => |s| .{ .path = try allocator.dupe(core.PathKey, &.{ .{ .time = 0, .value = s }, .{ .time = 1, .value = finish.path } }) },
    };
}

pub fn parseMotion(
    allocator: std.mem.Allocator,
    target: types.Object,
    curve: Value,
    duration_seconds: f64,
    keys_opt: ?[]const Value,
    rotate: []const u8,
    options: Options,
    resolver: anytype,
) !AnimationClip {
    const rotation = std.meta.stringToEnum(@FieldType(core.Motion, "rotate"), rotate) orelse return error.UnknownMotionRotation;
    const timing: core.Timing = .{
        .duration_seconds = duration_seconds,
        .repeat = options.repeat,
        .phase = options.phase,
    };
    try timing.validate();
    if (timing.duration_seconds == 0) return error.InvalidTiming;
    try options.easing.validate();
    const segments = try parsePathValue(allocator, curve, resolver);
    errdefer allocator.free(segments);
    const keys = if (keys_opt) |raw|
        try parseKeys(allocator, f64, raw, resolver, .scalar)
    else
        try allocator.dupe(core.ScalarKey, &.{ .{ .time = 0, .value = 0 }, .{ .time = 1, .value = 1 } });
    errdefer allocator.free(keys);
    const prop: core.Property = .{ .motion = .{ .path = segments, .rotate = rotation, .keys = keys } };
    try prop.validate();
    return .{
        .target = target,
        .spec = .{ .keys = prop },
        .timing = timing,
        .easing = options.easing,
        .smil = options.smil,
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
    if (controls.len != 4) return error.InvalidEasing;
    var spline: [4]f64 = undefined;
    for (controls, &spline) |control, *component| component.* = try numeric(control);
    const curve: core.Easing = .{ .spline = .{ .x1 = spline[0], .y1 = spline[1], .x2 = spline[2], .y2 = spline[3] } };
    try curve.validate();
    return curve;
}

pub fn dupeProperty(allocator: std.mem.Allocator, prop: core.Property) !core.Property {
    return switch (prop) {
        .translate => |k| .{ .translate = try allocator.dupe(core.PointKey, k) },
        .scale => |k| .{ .scale = try allocator.dupe(core.PointKey, k) },
        .rotate => |r| .{ .rotate = .{ .center = r.center, .keys = try allocator.dupe(core.ScalarKey, r.keys) } },
        .opacity => |k| .{ .opacity = try allocator.dupe(core.ScalarKey, k) },
        .stroke_width => |k| .{ .stroke_width = try allocator.dupe(core.ScalarKey, k) },
        .fill => |k| .{ .fill = try allocator.dupe(core.ColorKey, k) },
        .stroke => |k| .{ .stroke = try allocator.dupe(core.ColorKey, k) },
        .path => |keys| blk: {
            const out = try allocator.alloc(core.PathKey, keys.len);
            var copied: usize = 0;
            errdefer {
                for (out[0..copied]) |item| allocator.free(item.value);
                allocator.free(out);
            }
            for (keys, out) |item, *dst| {
                dst.* = .{ .time = item.time, .value = try allocator.dupe(Path.Segment, item.value) };
                copied += 1;
            }
            break :blk .{ .path = out };
        },
        .motion => |m| blk: {
            const path_copy = try allocator.dupe(Path.Segment, m.path);
            errdefer allocator.free(path_copy);
            const keys_copy = try allocator.dupe(core.ScalarKey, m.keys);
            break :blk .{ .motion = .{ .path = path_copy, .rotate = m.rotate, .keys = keys_copy } };
        },
    };
}

pub fn freeProperty(allocator: std.mem.Allocator, prop: core.Property) void {
    switch (prop) {
        .translate, .scale => |k| allocator.free(k),
        .rotate => |r| allocator.free(r.keys),
        .opacity, .stroke_width => |k| allocator.free(k),
        .fill, .stroke => |k| allocator.free(k),
        .path => |keys| {
            for (keys) |item| allocator.free(item.value);
            allocator.free(keys);
        },
        .motion => |m| {
            allocator.free(m.path);
            allocator.free(m.keys);
        },
    }
}

fn parsePointValue(raw: Value, comptime dimension: units.Dimension) !geometry.Point {
    if (raw != .vec2) return error.AnimationKeyRequiresPair;
    if (dimension.eql(.distance)) return try raw.vec2.nativePoint();
    if (!raw.vec2.dimension.eql(.scalar)) return error.DimensionMismatch;
    if (!raw.vec2.isFinite()) return error.NonFinite;
    return .{ .x = raw.vec2.x, .y = raw.vec2.y };
}

fn parseColorValue(raw: Value, resolver: anytype) !DisplayList.Color {
    if (comptime @TypeOf(resolver) == @TypeOf(null)) return error.ColorResolverRequired;
    const c = try resolver.animationColor(raw);
    if (!c.valid()) return error.InvalidColor;
    return c;
}

fn parsePathValue(allocator: std.mem.Allocator, raw: Value, resolver: anytype) ![]Path.Segment {
    if (comptime @TypeOf(resolver) == @TypeOf(null)) return error.PathResolverRequired;
    return allocator.dupe(Path.Segment, try resolver.animationPath(raw));
}

fn parseKeys(allocator: std.mem.Allocator, comptime T: type, input: []const Value, resolver: anytype, comptime dimension: units.Dimension) ![]const core.Key(T) {
    const result = try allocator.alloc(core.Key(T), input.len);
    var built: usize = 0;
    errdefer {
        if (T == []const Path.Segment) {
            for (result[0..built]) |item| allocator.free(item.value);
        }
        allocator.free(result);
    }
    for (input, result) |entry, *key| {
        const values = types.sequence(entry) orelse return error.InvalidAnimationKey;
        if (values.len != 2) return error.InvalidAnimationKey;
        const time = try numeric(values[0]);
        const raw = values[1];
        const value: T = if (T == f64)
            try dimensioned(raw, dimension)
        else if (T == geometry.Point)
            try parsePointValue(raw, dimension)
        else if (T == DisplayList.Color)
            try parseColorValue(raw, resolver)
        else if (T == []const Path.Segment)
            try parsePathValue(allocator, raw, resolver)
        else
            @compileError("unsupported animation key type");
        key.* = .{ .time = time, .value = value };
        built += 1;
    }
    return result;
}

fn numeric(value: Value) !f64 {
    const result = switch (value) {
        .int => |integer| @as(f64, @floatFromInt(integer)),
        .number => |number| number,
        else => return error.AnimationKeyRequiresNumber,
    };
    if (!std.math.isFinite(result)) return error.NonFinite;
    return result;
}

fn dimensioned(value: Value, dimension: units.Dimension) !f64 {
    if (value == .quantity) {
        if (!value.quantity.dimension.eql(dimension)) return error.DimensionMismatch;
        _ = try value.quantity.checked();
        return if (dimension.eql(.distance)) units.toPoints(value.quantity) else value.quantity.value;
    }
    return numeric(value);
}
