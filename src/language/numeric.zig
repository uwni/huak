//! Exact scalar arithmetic shared by the executor and compile-time optimizer.
const std = @import("std");
const Op = @import("bytecode.zig").Op;
const Mode = @import("Instruction.zig").Mode;
const Comparison = @import("drawing").expr.Comparison;
const types = @import("types.zig");
const Value = types.Value;
const units = types.units;

/// A parser or execution boundary may already establish finite scalar
/// inputs. Every operation still checks its newly computed result.
pub const ScalarInputs = enum { unchecked, finite };

pub const NumericError = error{ Overflow, DivisionByZero, NonFinite };
pub const ValueError = NumericError || units.Error || error{TypeMismatch};
pub const CompareError = NumericError || units.Error || error{ IncompatibleValues, NotOrderable };

pub fn extremum(kind: @import("drawing").expr.Extremum, a: Value, b: Value) !Value {
    const order = try units.compare(try types.asQuantity(a), try types.asQuantity(b));
    return if (kind.first().matches(order)) a else b;
}

pub fn negate(value: Value) ValueError!Value {
    try checkScalar(value);
    return negateScalarValidated(value);
}

pub fn checkScalar(value: Value) error{NonFinite}!void {
    switch (value) {
        .number => |n| if (!std.math.isFinite(n)) return error.NonFinite,
        .quantity => |q| _ = try q.checked(),
        else => {},
    }
}

pub fn negateScalarValidated(value: Value) ValueError!Value {
    return switch (value) {
        .int => |integer| .{ .int = try integerSubtract(0, integer) },
        .number => |x| .{ .number = -x },
        .quantity => |q| .{ .quantity = q.negate() },
        .vec2 => |pair| .{ .vec2 = if (pair.isFinite()) pair.scale(-1) else return error.NonFinite },
        .vec3 => |pair| .{ .vec3 = if (pair.isFinite()) pair.scale(-1) else return error.NonFinite },
        else => error.TypeMismatch,
    };
}

/// Exact ordering on finite scalars and strings, shared by the VM and optimizer.
pub fn compare(left: Value, right: Value) CompareError!std.math.Order {
    try checkScalar(left);
    try checkScalar(right);
    return compareValidated(left, right);
}

pub fn compareValidated(left: Value, right: Value) CompareError!std.math.Order {
    if (left == .quantity or right == .quantity) {
        const a = types.asQuantity(left) catch return error.IncompatibleValues;
        const b = types.asQuantity(right) catch return error.IncompatibleValues;
        return units.compareFinite(a, b);
    }
    return switch (left) {
        .int => |integer| switch (right) {
            .int => |other| compareFinite(integer, other),
            .number => |float| compareFinite(integer, float),
            else => error.IncompatibleValues,
        },
        .number => |float| switch (right) {
            .int => |integer| compareFinite(float, integer),
            .number => |other| compareFinite(float, other),
            else => error.IncompatibleValues,
        },
        .string => |string| if (right == .string) std.mem.order(u8, string, right.string) else error.IncompatibleValues,
        else => error.NotOrderable,
    };
}

/// The physical tags select exact int/float ordering versus quantity
/// comparison. In particular a scalar quantity still compares in f64.
pub fn compareFinite(a: anytype, b: anytype) units.Error!std.math.Order {
    if (@TypeOf(a) == units.Quantity or @TypeOf(b) == units.Quantity)
        return units.compareFinite(types.scalarQuantity(a), types.scalarQuantity(b));
    if (@TypeOf(a) == @TypeOf(b)) return std.math.order(a, b);
    if (@TypeOf(a) == i64) return compareIntegerFloat(a, b);
    return reverseOrder(compareIntegerFloat(b, a));
}

pub fn conversionMode(expected: types.Type, actual: types.Type) Mode {
    if (!expected.convertsOnStore(actual)) return .tagged;
    const target = expected.unwrap();
    return if (target.is(.number)) .to_number else if (target.is(.length)) .to_length else .to_angle;
}

/// Equality of non-container values; returns null for lists, dicts, records, and omitted slots.
pub fn primitiveEqual(left: Value, right: Value) CompareError!?bool {
    return primitiveEquality(left, right, compare);
}

pub fn primitiveEqualValidated(left: Value, right: Value) CompareError!?bool {
    return primitiveEquality(left, right, compareValidated);
}

fn primitiveEquality(left: Value, right: Value, comptime order: @TypeOf(compare)) CompareError!?bool {
    if (left.valueType().isScalar() and right.valueType().isScalar()) return (try order(left, right)) == .eq;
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
    return arithmetic(op, left, right, .unchecked);
}

/// Validation of aggregate and vector operands stays with their own rules.
pub fn arithmetic(op: Op, left: Value, right: Value, inputs: ScalarInputs) ValueError!Value {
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
    if (left == .int and right == .int) return arithmeticFinite(op, .tagged, left.int, right.int);
    const a = try types.asQuantity(left);
    const b = try types.asQuantity(right);
    if (inputs == .unchecked) {
        _ = try a.checked();
        _ = try b.checked();
    }
    if (left == .quantity or right == .quantity) return arithmeticFinite(op, .tagged, a, b);
    return arithmeticFinite(op, .tagged, a.value, b.value);
}

/// Resolve the dimension algebra once for each representable pair.
/// The checks at use also cover raw globals and hand-built modes. If a
/// hint is stale the ordinary operation owns domain and dimension errors.
const UnitPlan = struct {
    left: units.Dimension,
    right: units.Dimension,
    result: units.Dimension,
};

const plans = table: {
    @setEvalBranchQuota(20000);
    const Row = std.EnumArray(units.Arithmetic, ?UnitPlan);
    var entries = std.EnumArray(Mode, Row).initFill(Row.initFill(null));
    for (std.enums.values(Mode)) |mode| {
        const tags = mode.inputs() orelse continue;
        const a = tags[0].dimension() orelse continue;
        const b = tags[1].dimension() orelse continue;
        for (std.enums.values(units.Arithmetic)) |op| {
            const result = (op.resultDimension(a, b) catch continue) orelse continue;
            entries.getPtr(mode).set(op, .{ .left = a, .right = b, .result = result });
        }
    }
    break :table entries;
};

fn resultDimension(mode: Mode, op: units.Arithmetic, a: units.Dimension, b: units.Dimension) ?units.Dimension {
    const plan = plans.getPtrConst(mode).get(op) orelse return null;
    return if (plan.left.eql(a) and plan.right.eql(b)) plan.result else null;
}

/// The caller established finite inputs. Both tagged and typed paths
/// still check every integer overflow, domain and newly produced result.
pub fn arithmeticFinite(op: Op, mode: Mode, left: anytype, right: anytype) ValueError!Value {
    if (@TypeOf(left) == i64 and @TypeOf(right) == i64 and op.info().numeric == .same) {
        return .{ .int = try switch (op) {
            .add => integerAdd(left, right),
            .subtract => integerSubtract(left, right),
            .multiply => integerMultiply(left, right),
            .remainder => integerRemainder(left, right),
            else => return error.TypeMismatch,
        } };
    }
    const operation = arithmeticOp(op) orelse return error.TypeMismatch;
    const a = types.scalarQuantity(left);
    const b = types.scalarQuantity(right);
    if (@TypeOf(left) == units.Quantity or @TypeOf(right) == units.Quantity)
        return types.fromQuantity(try units.arithmeticFinite(operation, a, b, resultDimension(mode, operation, a.dimension, b.dimension)));
    return .{ .number = try operation.applyFinite(a.value, b.value) };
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
