//! Exact scalar arithmetic shared by the executor and compile-time optimizer.
const std = @import("std");
const Op = @import("bytecode.zig").Op;
const Comparison = @import("drawing").expr.Comparison;
const types = @import("types.zig");
const Value = types.Value;
const units = types.units;

pub const NumericError = error{ Overflow, DivisionByZero, NonFinite };
pub const ValueError = NumericError || units.Error || error{TypeMismatch};
pub const CompareError = NumericError || units.Error || error{ IncompatibleValues, NotOrderable };

pub fn extremum(kind: @import("drawing").expr.Extremum, a: Value, b: Value) !Value {
    const order = try units.compare(try types.asQuantity(a), try types.asQuantity(b));
    return if (kind.first().matches(order)) a else b;
}

pub fn negate(value: Value) ValueError!Value {
    return switch (value) {
        .int => |integer| .{ .int = try integerNegate(integer) },
        .number => |numeric_value| .{ .number = if (std.math.isFinite(numeric_value)) -numeric_value else return error.NonFinite },
        .quantity => |quantity| .{ .quantity = if (std.math.isFinite(quantity.value)) quantity.negate() else return error.NonFinite },
        .vec2 => |pair| .{ .vec2 = if (pair.isFinite()) pair.scale(-1) else return error.NonFinite },
        .vec3 => |pair| .{ .vec3 = if (pair.isFinite()) pair.scale(-1) else return error.NonFinite },
        else => error.TypeMismatch,
    };
}

/// Exact ordering on finite scalars and strings, shared by the VM and optimizer.
pub fn compare(left: Value, right: Value) CompareError!std.math.Order {
    if (left == .quantity or right == .quantity) {
        const a = types.asQuantity(left) catch return error.IncompatibleValues;
        const b = types.asQuantity(right) catch return error.IncompatibleValues;
        return units.compare(a, b);
    }
    return switch (left) {
        .int => |integer| switch (right) {
            .int => |other| std.math.order(integer, other),
            .number => |float| if (std.math.isFinite(float)) compareIntegerFloat(integer, float) else error.NonFinite,
            else => error.IncompatibleValues,
        },
        .number => |float| if (!std.math.isFinite(float)) error.NonFinite else switch (right) {
            .int => |integer| reverseOrder(compareIntegerFloat(integer, float)),
            .number => |other| if (std.math.isFinite(other)) std.math.order(float, other) else error.NonFinite,
            else => error.IncompatibleValues,
        },
        .string => |string| if (right == .string) std.mem.order(u8, string, right.string) else error.IncompatibleValues,
        else => error.NotOrderable,
    };
}

/// Equality of non-container values; returns null for lists, dicts, records, and omitted slots.
pub fn primitiveEqual(left: Value, right: Value) CompareError!?bool {
    if (left.valueType().isScalar() and right.valueType().isScalar()) return (try compare(left, right)) == .eq;
    if (std.meta.activeTag(left) != std.meta.activeTag(right)) return false;
    return switch (left) {
        .unit, .none => true,
        .boolean => |boolean_value| boolean_value == right.boolean,
        .string => |string| std.mem.eql(u8, string, right.string),
        inline .vec2, .vec3 => |v, tag| std.meta.eql(v, @field(right, @tagName(tag))),
        .handle => |handle| handle.eql(right.handle),
        .function => |fun| std.meta.eql(fun, right.function),
        .object => |object| std.meta.eql(object, right.object),
        .int, .number, .quantity => unreachable,
        .omitted, .list, .dict, .record => null,
    };
}

pub fn makeVector(comptime size: usize, coordinates: [size]Value) ValueError!Value {
    var dimension: ?units.Dimension = null;
    var components: [size]f64 = undefined;
    for (coordinates, &components) |value, *component| {
        const q = try (try types.asQuantity(value)).checked();
        component.* = q.value;
        if (q.value == 0 and q.dimension.eql(.scalar)) continue;
        if (dimension) |d| if (!d.eql(q.dimension)) return error.DimensionMismatch;
        dimension = q.dimension;
    }
    const d = dimension orelse units.Dimension.scalar;
    return if (size == 2) .{ .vec2 = .{ .x = components[0], .y = components[1], .dimension = d } } else .{ .vec3 = .{ .x = components[0], .y = components[1], .z = components[2], .dimension = d } };
}

pub fn makeVec2(x: Value, y: Value) ValueError!Value {
    return makeVector(2, .{ x, y });
}

pub fn arithmeticOp(op: Op) ?units.Arithmetic {
    return switch (op) {
        inline .add, .subtract, .multiply, .divide, .remainder, .power => |tag| @field(units.Arithmetic, @tagName(tag)),
        else => null,
    };
}

/// Static result of a binary operation on two scalars. A quantity with
/// unknown dimension can yield another quantity or a dimensionless number.
pub fn scalarBinaryType(op: Op, left: types.Type, right: types.Type) error{ DimensionMismatch, DimensionOverflow }!types.Type {
    const comparison = op.info().numeric == .boolean;
    const a = left.scalarDimension() orelse return if (comparison) .boolean else .scalar;
    const b = right.scalarDimension() orelse return if (comparison) .boolean else .scalar;
    if (comparison) {
        if (!a.eql(b)) return error.DimensionMismatch;
        return .boolean;
    }
    if (left.is(.int) and right.is(.int) and op.info().numeric == .same) return .int;
    const dimension = try arithmeticOp(op).?.resultDimension(a, b) orelse return .scalar;
    return types.Type.fromDimension(dimension);
}

pub fn comparisonOp(op: Op) ?Comparison {
    return switch (op) {
        inline .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => |tag| @field(Comparison, @tagName(tag)),
        else => null,
    };
}

pub fn valueArithmetic(op: Op, left: Value, right: Value) ValueError!Value {
    inline for (.{ "vec2", "vec3" }) |name| {
        const tag = @field(std.meta.Tag(Value), name);
        if (left == tag or right == tag) {
            const both = left == tag and right == tag;
            var result = @field(if (left == tag) left else right, name);
            if (both) {
                if (op != .add and op != .subtract) return error.TypeMismatch;
                const other = @field(right, name);
                const operation = arithmeticOp(op).?;
                _ = try operation.resultDimension(result.dimension, other.dimension);
                inline for (.{ "x", "y", "z" }) |axis| if (@hasField(@TypeOf(result), axis)) {
                    @field(result, axis) = try operation.scalar(@field(result, axis), @field(other, axis));
                };
            } else {
                if (op != .multiply and !(left == tag and op == .divide)) return error.TypeMismatch;
                const operation = arithmeticOp(op).?;
                const scalar = try types.asQuantity(if (left == tag) right else left);
                // A vector carries one dimension. Resolve it with the first
                // component so scalar checks retain their diagnostic order.
                const first = try units.arithmetic(operation, .{ .value = result.x, .dimension = result.dimension }, scalar);
                result.x = first.value;
                result.dimension = first.dimension;
                inline for (.{ "y", "z" }) |axis| if (@hasField(@TypeOf(result), axis)) {
                    @field(result, axis) = try operation.scalar(@field(result, axis), scalar.value);
                };
            }
            return @unionInit(Value, name, result);
        }
    }
    if (left == .int and right == .int and op.info().numeric == .same) {
        return .{ .int = try switch (op) {
            .add => integerAdd(left.int, right.int),
            .subtract => integerSubtract(left.int, right.int),
            .multiply => integerMultiply(left.int, right.int),
            .remainder => integerRemainder(left.int, right.int),
            else => return error.TypeMismatch,
        } };
    }
    const operation = arithmeticOp(op) orelse return error.TypeMismatch;
    const a = try types.asQuantity(left);
    const b = try types.asQuantity(right);
    if (left == .quantity or right == .quantity) return types.fromQuantity(try units.arithmetic(operation, a, b));
    return .{ .number = try operation.scalar(a.value, b.value) };
}

fn integerAdd(a: i64, b: i64) NumericError!i64 {
    const result = @addWithOverflow(a, b);
    if (result[1] != 0) return error.Overflow;
    return result[0];
}

fn integerSubtract(a: i64, b: i64) NumericError!i64 {
    const result = @subWithOverflow(a, b);
    if (result[1] != 0) return error.Overflow;
    return result[0];
}

fn integerMultiply(a: i64, b: i64) NumericError!i64 {
    const result = @mulWithOverflow(a, b);
    if (result[1] != 0) return error.Overflow;
    return result[0];
}

fn integerNegate(value: i64) NumericError!i64 {
    return integerSubtract(0, value);
}

fn integerRemainder(a: i64, b: i64) NumericError!i64 {
    if (b == 0) return error.DivisionByZero;
    if (b == -1) return 0;
    return @rem(a, b);
}

/// Compare mathematical values without rounding an integer to f64 first.
fn compareIntegerFloat(integer: i64, float: f64) std.math.Order {
    std.debug.assert(std.math.isFinite(float));
    if (float >= 9223372036854775808.0) return .lt;
    if (float < -9223372036854775808.0) return .gt;
    const truncated: i64 = @intFromFloat(float);
    const order = std.math.order(integer, truncated);
    if (order != .eq) return order;
    if (float > @trunc(float)) return .lt;
    if (float < @trunc(float)) return .gt;
    return .eq;
}

fn reverseOrder(order: std.math.Order) std.math.Order {
    return switch (order) {
        .lt => .gt,
        .eq => .eq,
        .gt => .lt,
    };
}

test "shared floating arithmetic preserves finite results and runtime errors" {
    try std.testing.expectEqual(@as(f64, 0.25), try units.Arithmetic.divide.scalar(1, 4));
    try std.testing.expectError(error.DivisionByZero, units.Arithmetic.divide.scalar(1, -0.0));
    try std.testing.expectError(error.DivisionByZero, units.Arithmetic.remainder.scalar(1, 0));
    try std.testing.expectError(error.NonFinite, units.Arithmetic.multiply.scalar(1e308, 2));
    try std.testing.expectError(error.NonFinite, units.Arithmetic.power.scalar(-1, 0.5));
}

test "shared dimensional arithmetic retains vectors quantities and unit ratios" {
    const centimetre: Value = .{ .quantity = try units.applyUnit(1, .cm) };
    const millimetre: Value = .{ .quantity = try units.applyUnit(1, .mm) };
    try std.testing.expectEqual(@as(f64, 10), (try valueArithmetic(.divide, centimetre, millimetre)).number);
    const vector = (try makeVec2(.{ .int = 0 }, centimetre)).vec2;
    try std.testing.expect(vector.dimension.eql(.distance));
    const scaled = (try valueArithmetic(.multiply, .{ .vec2 = vector }, centimetre)).vec2;
    try std.testing.expectEqual(units.Dimension{ .length = 2 }, scaled.dimension);
    try std.testing.expectEqual(@as(f64, 100), scaled.y);
    const normalized = (try valueArithmetic(.divide, .{ .vec2 = vector }, centimetre)).vec2;
    try std.testing.expect(normalized.dimension.eql(.scalar));
    try std.testing.expectEqual(@as(f64, 1), normalized.y);
    try std.testing.expectError(error.DimensionMismatch, makeVec2(.{ .int = 1 }, centimetre));
    try std.testing.expectError(error.DimensionMismatch, valueArithmetic(.add, centimetre, .{ .int = 1 }));
    try std.testing.expectError(error.DivisionByZero, valueArithmetic(.divide, centimetre, .{ .int = 0 }));
}
