//! Tensor-product Bézier patches with a color at each corner. Patch k maps
//! (u, v) in the unit square to the sum of `points[k][i * 4 + j]`
//! B_i(u) B_j(v), and its color there interpolates `colors[k]`, given at
//! (u, v) = (0, 0), (0, 1), (1, 1) and (1, 0), bilinearly in u and v: what
//! a PDF patch mesh with colors at its corners draws (with optional alpha
//! mask when translucent). Only the patches paint, later ones over earlier ones.
const std = @import("std");
const g = @import("../geometry.zig");
const drawing_style = @import("../style.zig");
const bits = drawing_style.bits;
const Store = drawing_style.Gradient.Store;
const Color = drawing_style.Color;
const ColorPatches = @This();

points: []const [16]g.Point,
colors: []const [4]Color,
margin: f64 = 0,
/// Set by style pools on the values they own: the immutable arrays
/// that the slices view. Leave it null when building a style; the
/// pool copies the arrays once.
shared: ?*Shared = null,

pub fn isOpaque(self: ColorPatches) bool {
    return drawing_style.allOpaque(std.mem.bytesAsSlice(Color, std.mem.sliceAsBytes(self.colors)));
}

pub fn hasInk(self: ColorPatches) bool {
    for (self.colors) |corners| for (corners) |color| if (color.a > 0) return true;
    return false;
}

pub fn validate(self: ColorPatches) error{ InvalidStyle, InvalidColor, NonFinite }!void {
    if (self.points.len == 0 or self.points.len != self.colors.len) return error.InvalidStyle;
    if (!std.math.isFinite(self.margin) or !(self.margin >= 0)) return error.InvalidStyle;
    for (self.points) |patch| for (patch) |point| if (!point.isFinite()) return error.NonFinite;
    for (self.colors) |corners| for (corners) |color| if (!color.valid()) return error.InvalidColor;
}

pub const Shared = Store.Shared(ColorPatches);

/// The arrays for a pool attached to `store`, or to none: the same
/// arrays when they already belong to that store, a fresh copy
/// otherwise.
pub fn pooled(self: ColorPatches, allocator: std.mem.Allocator, store: ?*Store) !ColorPatches {
    return Shared.pooled(allocator, store, self);
}

/// Adopts arrays already allocated from `store.lockedAllocator()` or `allocator`.
pub fn adopt(self: ColorPatches, allocator: std.mem.Allocator, store: ?*Store) !ColorPatches {
    return (try Shared.adopt(allocator, store, self)).view();
}

/// Pooled color patches hash once, when their arrays are created or adopted.
pub fn digest(self: ColorPatches) u64 {
    if (self.shared) |shared| return shared.digest;
    const hashBytes = std.hash.Wyhash.hash;
    var h = hashBytes(0, bits(self.points));
    h = hashBytes(h, bits(self.colors));
    return hashBytes(h, bits(&self.margin));
}

pub fn eql(a: ColorPatches, b: ColorPatches) bool {
    if (a.shared != null and b.shared != null) {
        if (a.shared == b.shared) return true;
        if (a.shared.?.digest != b.shared.?.digest) return false;
    }
    return std.mem.eql(u8, bits(&a.margin), bits(&b.margin)) and
        (a.points.len == b.points.len and (a.points.ptr == b.points.ptr or std.mem.eql(u8, bits(a.points), bits(b.points)))) and
        (a.colors.len == b.colors.len and (a.colors.ptr == b.colors.ptr or std.mem.eql(u8, bits(a.colors), bits(b.colors))));
}

pub fn dupe(self: ColorPatches, allocator: std.mem.Allocator) !ColorPatches {
    const points = try allocator.dupe([16]g.Point, self.points);
    errdefer allocator.free(points);
    return .{ .points = points, .colors = try allocator.dupe([4]Color, self.colors), .margin = self.margin };
}

pub fn free(self: ColorPatches, allocator: std.mem.Allocator) void {
    allocator.free(self.points);
    allocator.free(self.colors);
}
