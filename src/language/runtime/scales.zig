//! Decode scalar color tables for both runtime sampling and symbolic binding.
const std = @import("std");
const DisplayList = @import("drawing").DisplayList;
const types = @import("../types.zig");
const builtin = @import("../builtin.zig");
const Value = types.Value;
const Runtime = @import("../Runtime.zig");
const conversions = @import("conversions.zig");
const numeric = conversions.numeric;
const sequence = conversions.sequence;
const Color = DisplayList.Color;
const Gradient = DisplayList.Gradient;

pub fn spaceOf(value: ?Value) !Color.Space {
    const name = try conversions.string(value orelse return .rgb);
    return std.meta.stringToEnum(Color.Space, name) orelse error.InvalidColorSpace;
}

/// Borrow the scalar table after geometry has supplied the coordinate.
/// Only a mapped source additionally changes that coordinate.
const Prepared = struct {
    scale: Gradient.Scale,
    space: Color.Space = .rgb,
    remap: ?*const Gradient.PathGradient.Mapping = null,
};

pub fn prepared(self: *Runtime, value: Value, has_options: bool) !?Prepared {
    if (value != .handle or value.handle.kind != .gradient) return null;
    if (has_options) return error.InvalidStyle;
    const gradient = (try conversions.paint(self, value)).gradient;
    return switch (gradient.*) {
        .linear, .radial => |*ramp| .{ .scale = ramp.scale() },
        .path => |*ink| .{
            .scale = ink.scale,
            .space = ink.space,
            .remap = if (ink.coordinate == .mapped_source) &ink.coordinate else null,
        },
        .patches, .fan, .color_patches, .field => error.InvalidStyle,
    };
}

pub fn sample(self: *Runtime, arg: builtin.Arguments(.sample)) !Color {
    const space = try spaceOf(arg.space);
    const position = try Gradient.Coordinate.scalar(try numeric(arg.value));
    if (try prepared(self, arg.colors, arg.levels != null or arg.space != null)) |ink| {
        const at = if (ink.remap) |mapping| try mapping.apply(position) else position;
        return ink.scale.sample(at, ink.space);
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

pub fn readScale(self: *Runtime, allocator: std.mem.Allocator, color_list: Value, positions: ?Value) !Gradient.Scale {
    if (positions) |given| return (try stops(self, allocator, try stopLists(color_list, given))).scale();
    return .{ .colors = try colors(self, allocator, try sequence(color_list)) };
}

const StopLists = struct { colors: types.List, levels: types.List };

// Check the shape before allocating a potentially large patch mesh.
pub fn stopLists(color_list: Value, level_list: Value) !StopLists {
    const entries = try sequence(color_list);
    const levels = try sequence(level_list);
    if (entries.len() == 0 or entries.len() != levels.len()) return error.InvalidStyle;
    return .{ .colors = entries, .levels = levels };
}

pub fn stops(self: *Runtime, allocator: std.mem.Allocator, lists: StopLists) !DisplayList.Gradient.Stops {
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

pub fn numbers(allocator: std.mem.Allocator, values: types.List) ![]f64 {
    const result = try allocator.alloc(f64, values.len());
    errdefer allocator.free(result);
    for (result, 0..) |*dest, i| dest.* = try numeric(values.get(i));
    return result;
}
