//! Builtins of the math namespace and vectors.
const std = @import("std");
const g = @import("drawing").geometry;
const types = @import("../types.zig");
const units = types.units;
const numeric_ops = @import("../numeric.zig");
const special = @import("special.zig");
const builtin = @import("../builtin.zig");
const Value = types.Value;
const conversions = @import("conversions.zig");
const angular = conversions.angular;
const number = conversions.number;
const numeric = types.asNumber;

/// The math namespace and vectors.
pub fn invoke(comptime id: builtin.Id, arg: builtin.Arguments(id)) !Value {
    switch (id) {
        .tan => return number(@tan(try angular(arg.angle))),
        .sin, .cos, .abs, .sqrt => {
            const input = if (id == .sin or id == .cos) arg.angle else arg.value;
            const op = @field(units.Unary, @tagName(id));
            return types.fromQuantity(try op.apply(try types.asQuantity(input)));
        },
        .gamma, .lgamma => {
            const x = try numeric(arg.value);
            if (x <= 0 and x == @trunc(x)) return error.DomainError;
            return number(if (id == .gamma) std.math.gamma(f64, x) else std.math.lgamma(f64, x));
        },
        .beta => return number(try special.beta(try numeric(arg.a), try numeric(arg.b))),
        .erf => return number(special.erf(try numeric(arg.value))),
        .erfc => return number(special.erfc(try numeric(arg.value))),
        .log, .log10, .floor, .ceil, .round => {
            const x = try numeric(arg.value);
            if ((id == .log or id == .log10) and x <= 0) return error.DomainError;
            return .{ .number = try @field(units.Unary, @tagName(id)).scalar(x) };
        },
        .min, .max => return numeric_ops.extremum(if (id == .min) .min else .max, arg.a, arg.b),
        .pow => return types.fromQuantity(try units.arithmetic(.power, try types.asQuantity(arg.base), try types.asQuantity(arg.exponent))),
        .atan2 => {
            const y = try types.asQuantity(arg.y);
            const x = try types.asQuantity(arg.x);
            _ = try units.compare(y, x);
            return .{ .quantity = .{ .value = std.math.atan2(y.value, x.value), .dimension = .rotation } };
        },
        .vec2 => return numeric_ops.makeVector(2, .{ arg.x, arg.y }, .unchecked),
        .vec3 => return numeric_ops.makeVector(3, .{ arg.x, arg.y, arg.z }, .unchecked),
        .dot, .norm, .unit => switch (if (id == .dot) arg.a else arg.value) {
            inline .vec2, .vec3 => |v, tag| {
                if (!v.isFinite()) return error.NonFinite;
                if (id == .dot) {
                    if (arg.b != tag) return error.TypeMismatch;
                    const w = @field(arg.b, @tagName(tag));
                    const dot = v.x * w.x + v.y * w.y + (if (tag == .vec3) v.z * w.z else 0);
                    return types.fromQuantity(try (units.Quantity{ .value = dot, .dimension = try v.dimension.combine(w.dimension, false) }).checked());
                }
                if (id == .norm) {
                    const xy = std.math.hypot(v.x, v.y);
                    return types.fromQuantity(try (units.Quantity{ .value = if (tag == .vec3) std.math.hypot(xy, v.z) else xy, .dimension = v.dimension }).checked());
                }
                if (tag == .vec2) {
                    const n = try (g.Point{ .x = v.x, .y = v.y }).normalized();
                    return .{ .vec2 = .{ .x = n.x, .y = n.y } };
                } else {
                    const max = @max(@abs(v.x), @abs(v.y), @abs(v.z));
                    if (max == 0) return error.ZeroVector;
                    const n: types.Vec3 = .{ .x = v.x / max, .y = v.y / max, .z = v.z / max };
                    return .{ .vec3 = n.scale(1 / std.math.hypot(std.math.hypot(n.x, n.y), n.z)) };
                }
            },
            else => return error.TypeMismatch,
        },
        .lerp => {
            const difference = try numeric_ops.valueArithmetic(.subtract, arg.b, arg.a);
            return numeric_ops.valueArithmetic(.add, arg.a, try numeric_ops.valueArithmetic(.multiply, difference, arg.t));
        },
        else => comptime unreachable,
    }
}
