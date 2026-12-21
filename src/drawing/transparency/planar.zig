//! On a rectangle use one axial ramp for rank <= 1 affine RGB,
//! otherwise use the tensor patch exactly when all channels are bilinear.
const std = @import("std");
const g = @import("../geometry.zig");
const style = @import("../style.zig");
const axis = @import("axis.zig");
const coord = @import("coordinates.zig");
const Vec = coord.Vec;
const Q = @import("../algebra.zig").Rational;
const proof = @import("linearity.zig");
const P = proof.Polynomial;
const Channel = proof.Channel;
const Color = style.Color;
const Rgba = @import("../enclosure.zig").Rgba;
const Expr = @import("../transparency.zig").Expr;

fn channels(input: axis.Input, box: g.BBox) !Rgba(Channel) {
    const f = input.field;
    const a = f.origin.x.arena();
    var result: Rgba(Channel) = undefined;
    const scale = input.source.scale();
    if (input.constant) {
        inline for (.{ "r", "g", "b", "a" }) |name| @field(result, name).poly = try P.constant(a, @field(scale.colors[0], name));
        return result;
    }
    if (f.radial) return error.OverlappingVaryingPaints;
    const zero = try Q.from(a, 0);
    const one = try Q.from(a, 1);
    const range = try f.bounds(box);
    if (try range.low.less(zero) or try one.less(range.high)) return error.OverlappingVaryingPaints;
    const t = try P.init(a, 2, 2);
    const length = try f.direction.dot(f.direction);
    t.c[0] = (try (try f.direction.dot(f.origin)).div(length)).neg();
    t.c[1] = try f.direction.x.div(length);
    t.c[2] = try f.direction.y.div(length);
    if (!try proof.onRange(t, scale, range, &result)) return error.OverlappingVaryingPaints;
    return result;
}

fn normal(p: P) !Vec {
    const zero = try Q.from(p.arena(), 0);
    return .{ .x = if (p.nx >= 2) p.get(1, 0) else zero, .y = if (p.ny >= 2) p.get(0, 1) else zero };
}

fn at(rgb: [3]P, point: Vec) !Color {
    var c: Color = .{};
    inline for (.{ "r", "g", "b" }, rgb) |name, p| {
        var v = try p.c[0].add(try (try normal(p)).dot(point));
        if (p.nx > 1 and p.ny > 1 and !p.get(1, 1).zero()) v = try v.add(try p.get(1, 1).mul(try point.x.mul(point.y)));
        @field(c, name) = std.math.clamp(v.float(), 0, 1);
    }
    return c;
}

pub fn reduce(self: anytype, value: *const Expr, ids: []const u32, inputs: []const axis.Input, box: g.BBox) !style.Gradient {
    const a = inputs[0].field.origin.x.arena();
    const leaves = try a.alloc(Rgba(Channel), ids.len);
    for (inputs, leaves) |input, *leaf| leaf.* = try channels(input, box);
    const result = try proof.compose(self, value, ids, leaves);
    if (!result.fits(.bilinear)) return error.OverlappingVaryingPaints;
    const rgb = result.rgb;
    if (!result.fits(.affine)) return tensor(self.arena, rgb, box);
    var direction: ?Vec = null;
    for (rgb) |p| {
        const v = try normal(p);
        if (v.x.zero() and v.y.zero()) continue;
        if (direction) |u| {
            if (!(try u.cross(v)).zero()) return tensor(self.arena, rgb, box);
        } else direction = v;
    }
    const colors = try self.arena.alloc(Color, 2);
    if (direction) |v| {
        const lo = try Vec.from(a, box.min);
        const hi = try Vec.from(a, box.max);
        const start = Vec{ .x = if (v.x.negative()) hi.x else lo.x, .y = if (v.y.negative()) hi.y else lo.y };
        const end = Vec{ .x = if (v.x.negative()) lo.x else hi.x, .y = if (v.y.negative()) lo.y else hi.y };
        const delta = try v.dot(try end.sub(start));
        const d = try v.scale(try delta.div(try v.dot(v)));
        const field = coord.Field{ .origin = start, .direction = d, .radial = false };
        colors[0] = try at(rgb, start);
        colors[1] = try at(rgb, end);
        return .{ .linear = try axis.ramp(field, .{ .colors = colors }) };
    }
    @memset(colors, try at(rgb, inputs[0].field.origin));
    return .{ .linear = try axis.ramp(inputs[0].field, .{ .colors = colors }) };
}

fn tensor(a: std.mem.Allocator, rgb: [3]P, box: g.BBox) !style.Gradient {
    const mesh = @import("../color_patches.zig");
    const nets = try a.alloc([16]g.Point, 1);
    const colors = try a.alloc([4]Color, 1);
    nets[0] = mesh.plane(box.min, box.max);
    for (mesh.corner_index, &colors[0]) |i, *c| {
        c.* = try at(rgb, try Vec.from(rgb[0].arena(), nets[0][i]));
    }
    return .{ .color_patches = .{ .points = nets, .colors = colors } };
}
