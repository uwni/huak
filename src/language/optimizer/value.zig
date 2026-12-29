//! Exact immutable values shared by folding and data-flow propagation.
const std = @import("std");
const bc = @import("../bytecode.zig");
const numeric = @import("../numeric.zig");
const types = @import("../types.zig");
const units = types.units;
const Value = bc.Value;

pub const Key = struct {
    tag: enum { unit, none, int, number, quantity, boolean, string, vec2, vec3 },
    a: u64 = 0,
    b: u64 = 0,
    c: u64 = 0,
    dimension: units.Dimension = .scalar,
    bytes: []const u8 = &.{},
};
pub const KeyContext = struct {
    pub fn hash(_: @This(), key: Key) u64 {
        const seed: u64 = @backingInt(key.tag);
        const digest = std.hash.Wyhash.hash;
        return switch (key.tag) {
            .string => digest(seed, key.bytes),
            .unit, .none, .boolean, .number, .int => digest(seed, std.mem.asBytes(&key.a)),
            .quantity, .vec2, .vec3 => digest(digest(seed, std.mem.asBytes(&key.dimension)), std.mem.asBytes(&[3]u64{ key.a, key.b, key.c })),
        };
    }
    pub fn eql(_: @This(), a: Key, b: Key) bool {
        return a.tag == b.tag and a.a == b.a and a.b == b.b and a.c == b.c and a.dimension.eql(b.dimension) and std.mem.eql(u8, a.bytes, b.bytes);
    }
};
pub fn keyOf(value: Value) ?Key {
    return switch (value) {
        .unit => .{ .tag = .unit },
        .none => .{ .tag = .none },
        .int => |v| .{ .tag = .int, .a = @bitCast(v) },
        .number => |v| .{ .tag = .number, .a = @bitCast(v) },
        .quantity => |v| .{ .tag = .quantity, .a = @bitCast(v.value), .dimension = v.dimension },
        .boolean => |v| .{ .tag = .boolean, .a = @intFromBool(v) },
        .string => |v| .{ .tag = .string, .bytes = v },
        .vec2 => |v| .{ .tag = .vec2, .a = @bitCast(v.x), .b = @bitCast(v.y), .dimension = v.dimension },
        .vec3 => |v| .{ .tag = .vec3, .a = @bitCast(v.x), .b = @bitCast(v.y), .c = @bitCast(v.z), .dimension = v.dimension },
        .omitted, .list, .dict, .record, .handle, .function, .object => null,
    };
}

pub fn scalarValid(value: Value) bool {
    switch (value) {
        .unit, .none, .int, .boolean, .string => return true,
        .number, .quantity, .vec2, .vec3 => numeric.checkFinite(value) catch return false,
        .omitted, .list, .dict, .record, .handle, .function, .object => return false,
    }
    return true;
}

pub fn unaryValidated(op: bc.Op, operand: Value) ?Value {
    return switch (op) {
        .logical_not => if (operand == .boolean) .{ .boolean = !operand.boolean } else null,
        .positive => switch (operand) {
            .int, .number, .quantity, .vec2, .vec3 => operand,
            else => null,
        },
        .negate => numeric.negateValidated(operand) catch null,
        else => null,
    };
}

pub fn binaryValidated(op: bc.Op, left: Value, right: Value) ?Value {
    switch (op) {
        .equal, .not_equal => {
            const equal = (numeric.primitiveEqualValidated(left, right) catch return null) orelse return null;
            return .{ .boolean = if (op == .equal) equal else !equal };
        },
        .less, .less_equal, .greater, .greater_equal => {
            const order = numeric.compareValidated(left, right) catch return null;
            return .{ .boolean = numeric.comparisonOp(op).?.matches(order) };
        },
        .make_vec2 => return numeric.makeVector(2, .{ left, right }, .finite) catch return null,
        .add, .subtract, .multiply, .divide, .remainder, .power => {
            return numeric.arithmetic(op, left, right, .finite) catch return null;
        },
        else => return null,
    }
}

/// Representation equality keeps signed zero and quantity dimensions distinct.
pub fn exactSame(left: Value, right: Value) bool {
    const a = keyOf(left) orelse return false;
    const b = keyOf(right) orelse return false;
    return (KeyContext{}).eql(a, b);
}
