//! A scale on an oriented centerline. No path, measure or trace belongs
//! to the style. One immutable description can paint unrelated curves.
const std = @import("std");
const style = @import("../style.zig");
const Gradient = style.Gradient;
const Color = style.Color;
const bits = style.bits;
const PathGradient = @This();

pub const Domain = struct { from: [2]f64, to: [2]f64 };

/// The two source forms share the same clock. Keeping the optional domain
/// in the tag avoids another discriminator in every Gradient.
pub const Mapping = union(enum) {
    arc_length: Gradient.Coordinate.Scope,
    source,
    mapped_source: Domain,

    /// The input is already an oriented source parameter or a normalized
    /// distance. Only a declared affine correspondence changes its value.
    pub fn apply(self: *const Mapping, value: Gradient.Coordinate) !Gradient.Coordinate {
        return switch (self.*) {
            .source, .arc_length => value,
            .mapped_source => |d| value.remap(d.from, d.to),
        };
    }
};

coordinate: Mapping,
scale: Gradient.Scale,
space: Color.Space = .rgb,
/// Per-channel interpolation tolerance, independent of geometry tolerance.
color_tolerance: f64 = Color.tolerance,

/// Only a distance axis needs a second approximation after converting
/// to an RGB scale. Source parameters are affine on each ribbon strip.
pub fn interpolationBudget(mapping: Mapping, tolerance: f64) f64 {
    return if (mapping == .arc_length) tolerance * 0.5 else tolerance;
}

pub fn validate(self: *const PathGradient) !void {
    try self.scale.validate();
    if (!(self.color_tolerance > 0) or !std.math.isFinite(self.color_tolerance)) return error.InvalidTolerance;
    if (self.coordinate == .mapped_source) {
        const domain = self.coordinate.mapped_source;
        const first = try Gradient.Coordinate.scalar(domain.from[0]);
        _ = try first.remap(domain.from, domain.to);
    }
}

pub fn dupe(self: PathGradient, allocator: std.mem.Allocator) !PathGradient {
    var result = self;
    result.scale = try self.scale.dupe(allocator);
    return result;
}

pub fn hash(self: *const PathGradient, seed: u64) u64 {
    const bytes = std.hash.Wyhash.hash;
    var h = bytes(seed, &.{ @backingInt(self.space), @backingInt(std.meta.activeTag(self.coordinate)) });
    h = bytes(h, bits(&self.color_tolerance));
    h = switch (self.coordinate) {
        .source => h,
        .arc_length => |scope| bytes(h, &.{@backingInt(scope)}),
        .mapped_source => |*domain| bytes(h, bits(&(domain.from ++ domain.to))),
    };
    return self.scale.hash(h);
}

pub fn eql(a: *const PathGradient, b: *const PathGradient) bool {
    if (a.space != b.space or a.color_tolerance != b.color_tolerance) return false;
    if (std.meta.activeTag(a.coordinate) != std.meta.activeTag(b.coordinate)) return false;
    const same = switch (a.coordinate) {
        .source => true,
        .arc_length => |scope| scope == b.coordinate.arc_length,
        .mapped_source => |*domain| std.mem.eql(u8, bits(&domain.from), bits(&b.coordinate.mapped_source.from)) and
            std.mem.eql(u8, bits(&domain.to), bits(&b.coordinate.mapped_source.to)),
    };
    return same and a.scale.eql(b.scale);
}
