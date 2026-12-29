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
            const op = comptime builtin.unary(id).?;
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
            const op = comptime builtin.unary(id).?;
            return .{ .number = try op.scalar(x) };
        },
        .min, .max => return numeric_ops.extremum(if (id == .min) .min else .max, arg.a, arg.b, .unchecked),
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
            try numeric_ops.checkScalar(arg.t);
            const scaled = try numeric_ops.arithmetic(.multiply, difference, arg.t, .finite);
            return numeric_ops.arithmetic(.add, arg.a, scaled, .finite);
        },
        else => comptime unreachable,
    }
}

test "real reductions respect replacement builtins, budget and domain errors" {
    const t = std.testing;
    const Machine = @import("../Machine.zig");
    const compiler = @import("../compiler.zig");
    const Override = struct {
        fn call(_: ?*anyopaque, _: std.mem.Allocator, _: builtin.Id, _: []const Value, _: ?*Machine) anyerror!Value {
            return .{ .number = 1 };
        }
    };
    var library: @import("libtypst").Library = undefined;
    const valid = [_][]const u8{
        "math.sin(x)*math.cos(x)*math.cos(0.25)",
        "math.sqrt(x)",
        "math.abs(x-0.75)",
        "math.log(x)",
        "math.log10(x)",
        "math.floor(x-0.5)",
        "math.ceil(x-0.5)",
        "math.round(x-0.5)",
    };
    const invalid = [_][]const u8{
        "math.sqrt(0.95-x)",
        "math.sqrt((x-0.4)*(x-0.6))",
        "math.log(1.0-x)",
        "math.log(0.5-x)",
        "math.log10(1.0-x)",
        "math.log10(0.5-x)",
    };
    for (valid ++ invalid, 0..) |term, i| {
        var runtime = try @import("../Runtime.zig").init(t.allocator, t.allocator, &library, .{});
        defer runtime.deinit();
        const host = runtime.host();
        var plain = host.vtable.*;
        plain.allowsUnaryReduction = null;
        var replaced = host.vtable.*;
        replaced.callBuiltin = Override.call;
        const text = try t.allocator.print("s:=0.0\nfor j in 1:17 do\n x:=j/17\n s=s+({s})\nend\nresult:=s\n", .{term});
        defer t.allocator.free(text);
        var diagnostic: ?compiler.Diagnostic = null;
        var p = try compiler.compile(t.allocator, text, "unary.huak", .{}, &diagnostic);
        defer p.deinit();
        var custom = try Machine.init(t.allocator, &p, .{ .ptr = host.ptr, .vtable = &replaced }, .{});
        defer custom.deinit();
        _ = try custom.execute(&.{});
        try t.expectEqual(17.0, custom.getGlobal("s").?.number);
        for ([_]u64{ 100, 1000 }) |limit| {
            var a = try Machine.init(t.allocator, &p, host, .{ .instructions = limit });
            defer a.deinit();
            var b = try Machine.init(t.allocator, &p, .{ .ptr = host.ptr, .vtable = &plain }, .{ .instructions = limit });
            defer b.deinit();
            if (i < valid.len and limit == 1000) {
                _ = try a.execute(&.{});
                _ = try b.execute(&.{});
            } else {
                try t.expectError(error.RuntimeFailed, a.execute(&.{}));
                try t.expectError(error.RuntimeFailed, b.execute(&.{}));
                try t.expectEqualDeep(b.cursor, a.cursor);
                try t.expectEqualDeep(b.failure.?.trace, a.failure.?.trace);
                try t.expectEqualStrings(b.failure.?.text(), a.failure.?.text());
            }
            try t.expectEqual(b.steps, a.steps);
            const expected: u64 = @bitCast(b.getGlobal("s").?.number);
            const actual: u64 = @bitCast(a.getGlobal("s").?.number);
            try t.expectEqual(expected, actual);
        }
        if (i == 0) {
            var outputs = try runtime.takeOutputs(&.{});
            defer outputs.deinit();
            var closed = try Machine.init(t.allocator, &p, host, .{});
            defer closed.deinit();
            try t.expectError(error.RuntimeFailed, closed.execute(&.{}));
            try t.expectEqual(0.0, closed.getGlobal("s").?.number);
        }
    }
}

test "interpolation checks the weight and every newly computed component" {
    const t = std.testing;
    const a: Value = .{ .vec3 = .{ .x = 0, .y = 2, .z = -4, .dimension = .distance } };
    var b: Value = .{ .vec3 = .{ .x = 4, .y = 0, .z = 8, .dimension = .distance } };
    const half: Value = .{ .number = 0.5 };
    const vector = (try invoke(.lerp, .{ .a = a, .b = b, .t = half })).vec3;
    try t.expectEqualDeep(types.Vec3{ .x = 2, .y = 1, .z = 2, .dimension = .distance }, vector);
    try t.expectError(error.NonFinite, invoke(.lerp, .{ .a = a, .b = b, .t = .{ .number = std.math.nan(f64) } }));
    b.vec3.z = std.math.floatMax(f64);
    try t.expectError(error.NonFinite, invoke(.lerp, .{ .a = a, .b = b, .t = .{ .int = 2 } }));
    b.vec3.z = std.math.inf(f64);
    try t.expectError(error.NonFinite, invoke(.lerp, .{ .a = a, .b = b, .t = half }));
    b.vec3.dimension = .rotation;
    try t.expectError(error.DimensionMismatch, invoke(.lerp, .{ .a = a, .b = b, .t = .{ .number = std.math.inf(f64) } }));
    const low: Value = .{ .vec2 = .{ .x = 0, .y = std.math.floatMax(f64) / 2 } };
    const high: Value = .{ .vec2 = .{ .x = 0, .y = std.math.floatMax(f64) } };
    try t.expectError(error.NonFinite, invoke(.lerp, .{ .a = low, .b = high, .t = .{ .int = 2 } }));
}
