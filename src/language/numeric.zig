//! Arithmetic shared by the executor and compile-time optimizer.
const std = @import("std");
const Op = @import("bytecode.zig").Op;
const Mode = @import("Instruction.zig").Mode;
const Comparison = @import("drawing").expr.Comparison;
const types = @import("types.zig");
const Value = types.Value;
const units = types.units;

/// Includes every component of a vector. It never covers a new result.
pub const Inputs = enum { unchecked, finite };

pub const NumericError = error{ Overflow, DivisionByZero, NonFinite };
pub const ValueError = NumericError || units.Error || error{TypeMismatch};
pub const CompareError = NumericError || units.Error || error{ IncompatibleValues, NotOrderable };

pub fn extremum(kind: @import("drawing").expr.Extremum, a: Value, b: Value, inputs: Inputs) !Value {
    if (!a.valueType().isScalar() or !b.valueType().isScalar()) return error.TypeMismatch;
    const order = if (inputs == .finite) try compareValidated(a, b) else try compare(a, b);
    return if (kind.first().matches(order)) a else b;
}

pub fn negate(value: Value) ValueError!Value {
    try checkFinite(value);
    return negateValidated(value);
}

pub fn checkFinite(value: Value) error{NonFinite}!void {
    switch (value) {
        inline .vec2, .vec3 => |v| if (!v.isFinite()) return error.NonFinite,
        else => try checkScalar(value),
    }
}

pub fn checkScalar(value: Value) error{NonFinite}!void {
    switch (value) {
        .number => |n| if (!std.math.isFinite(n)) return error.NonFinite,
        .quantity => |q| _ = try q.checked(),
        else => {},
    }
}

pub fn negateValidated(value: Value) ValueError!Value {
    return switch (value) {
        .int => |integer| .{ .int = try integerSubtract(0, integer) },
        .number => |x| .{ .number = -x },
        .quantity => |q| .{ .quantity = q.negate() },
        inline .vec2, .vec3 => |v, tag| @unionInit(Value, @tagName(tag), v.scale(-1)),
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
pub fn primitiveEqualValidated(left: Value, right: Value) CompareError!?bool {
    if (left.valueType().isScalar() and right.valueType().isScalar()) return (try compareValidated(left, right)) == .eq;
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

pub fn makeVector(comptime size: usize, coordinates: [size]Value, inputs: Inputs) ValueError!Value {
    var dimension: ?units.Dimension = null;
    var components: [size]f64 = undefined;
    for (coordinates, &components) |value, *component| {
        const q = try types.asQuantity(value);
        if (inputs == .unchecked) _ = try q.checked();
        component.* = q.value;
        if (q.value == 0 and q.dimension.eql(.scalar)) continue;
        if (dimension) |d| if (!d.eql(q.dimension)) return error.DimensionMismatch;
        dimension = q.dimension;
    }
    const d = dimension orelse units.Dimension.scalar;
    return if (size == 2) .{ .vec2 = .{ .x = components[0], .y = components[1], .dimension = d } } else .{ .vec3 = .{ .x = components[0], .y = components[1], .z = components[2], .dimension = d } };
}

pub fn arithmeticOp(op: Op) ?units.Arithmetic {
    return switch (op) {
        inline .add, .subtract, .multiply, .divide, .remainder, .power => |tag| @field(units.Arithmetic, @tagName(tag)),
        else => null,
    };
}

/// The common dimension of two compatible inputs on success. A bare
/// number establishes the dimension, but not an integer or float tag.
pub fn sharedDimension(a: types.Type, b: types.Type) types.Type {
    if (a.scalarDimension()) |d| return .fromDimension(d);
    if (b.scalarDimension()) |d| return .fromDimension(d);
    if (a.is(.quantity) or b.is(.quantity)) return .quantity;
    return .scalar;
}

/// Static scalar operations and symbolic powers with a scalar exponent. A quantity with
/// unknown dimension can yield another quantity or a dimensionless number.
pub fn scalarBinaryType(op: Op, left: types.Type, right: types.Type) error{ DimensionMismatch, DimensionOverflow }!types.Type {
    // The exponent must admit a number even when the base has no known dimension.
    if (op == .power) {
        if (!types.Type.number.accepts(right)) return error.DimensionMismatch;
        if (left.is(.expr)) return .expr;
    }
    const comparison = op.info().numeric == .boolean;
    if (comparison or op == .add or op == .subtract or op == .remainder) {
        // A quantity can share a unit with a length or angle, never a bare number.
        if (left.common(right) == null) return error.DimensionMismatch;
        if (comparison) return .boolean;
        if (left.is(.int) and right.is(.int)) return .int;
        return sharedDimension(left, right);
    }
    const a = left.scalarDimension() orelse return .scalar;
    const b = right.scalarDimension() orelse return .scalar;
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

pub fn arithmetic(op: Op, left: Value, right: Value, inputs: Inputs) ValueError!Value {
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
                    const a = @field(result, axis);
                    const b = @field(other, axis);
                    @field(result, axis) = if (inputs == .finite) try operation.applyFinite(a, b) else try operation.scalar(a, b);
                };
            } else {
                if (op != .multiply and !(left == tag and op == .divide)) return error.TypeMismatch;
                const operation = arithmeticOp(op).?;
                const scalar = try types.asQuantity(if (left == tag) right else left);
                // A vector carries one dimension. Resolve it with the first
                // component so scalar checks retain their diagnostic order.
                const x: units.Quantity = .{ .value = result.x, .dimension = result.dimension };
                const first = if (inputs == .finite)
                    try units.arithmeticFinite(operation, x, scalar, null)
                else
                    try units.arithmetic(operation, x, scalar);
                result.x = first.value;
                result.dimension = first.dimension;
                inline for (.{ "y", "z" }) |axis| if (@hasField(@TypeOf(result), axis)) {
                    const component = @field(result, axis);
                    if (inputs == .unchecked and !std.math.isFinite(component)) return error.NonFinite;
                    @field(result, axis) = try operation.applyFinite(component, scalar.value);
                };
            }
            return @unionInit(Value, name, result);
        }
    }
    if (left == .int and right == .int) return arithmeticFinite(op, null, left.int, right.int);
    const a = try types.asQuantity(left);
    const b = try types.asQuantity(right);
    if (inputs == .unchecked) {
        _ = try a.checked();
        _ = try b.checked();
    }
    if (left == .quantity or right == .quantity) return arithmeticFinite(op, null, a, b);
    return arithmeticFinite(op, null, a.value, b.value);
}

/// A sparse per-function column for arithmetic with statically known
/// dimensions. The instruction mode only describes physical payloads.
/// A nonzero dimension has at least one nonzero i8 component, so every
/// exponent yielding another representable dimension fits in an i16.
pub const UnitPlan = struct {
    pc: u32,
    left: units.Dimension,
    right: units.Dimension,
    result: units.Dimension,
    exponent: i16,

    /// Matching two saved dimensions cannot improve on the single
    /// equality check for addition, subtraction and remainder.
    pub fn useful(op: Op) bool {
        return op == .multiply or op == .divide or op == .power;
    }

    pub fn init(pc: u32, op: units.Arithmetic, a: units.Dimension, b: units.Dimension, exponent: ?i16) ?UnitPlan {
        const fixed = op.resultDimension(a, b) catch return null;
        const power = if (fixed == null) exponent orelse return null else 0;
        const result = fixed orelse (a.powered(power) catch return null);
        return .{ .pc = pc, .left = a, .right = b, .result = result, .exponent = power };
    }

    pub fn valid(self: UnitPlan, op: Op) bool {
        const operation = arithmeticOp(op) orelse return false;
        const plan = init(self.pc, operation, self.left, self.right, self.exponent) orelse return false;
        return self.result.eql(plan.result);
    }

    /// Host values and hand-built code can disagree with the compiler.
    /// In that case the dynamic operation still owns any diagnostics.
    pub fn match(self: UnitPlan, op: Op, a: units.Quantity, b: units.Quantity) ?units.Dimension {
        if (!self.left.eql(a.dimension) or !self.right.eql(b.dimension)) return null;
        if (op == .power and !self.left.eql(.scalar) and b.value != @as(f64, @floatFromInt(self.exponent))) return null;
        return self.result;
    }

    pub fn order(ip: usize, plan: UnitPlan) std.math.Order {
        return std.math.order(ip, plan.pc);
    }
};

/// The caller established finite inputs. Both tagged and typed paths
/// still check every integer overflow, domain and newly produced result.
pub fn arithmeticFinite(op: Op, known: ?units.Dimension, left: anytype, right: anytype) ValueError!Value {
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
        return types.fromQuantity(try units.arithmeticFinite(operation, a, b, known));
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

test "an unknown unit can match a dimension but cannot be a plain number" {
    const t = std.testing;
    for ([_]Op{ .add, .subtract, .remainder, .less, .equal }) |op| {
        try t.expectError(error.DimensionMismatch, scalarBinaryType(op, .quantity, .int));
        try t.expectError(error.DimensionMismatch, scalarBinaryType(op, .number, .quantity));
        _ = try scalarBinaryType(op, .quantity, .angle);
        _ = try scalarBinaryType(op, .scalar, .number);
    }
    _ = try scalarBinaryType(.multiply, .quantity, .int);
    _ = try scalarBinaryType(.divide, .number, .quantity);
}

test "shared floating arithmetic preserves finite results and runtime errors" {
    try std.testing.expectEqual(@as(f64, 0.25), try units.Arithmetic.divide.scalar(1, 4));
    try std.testing.expectError(error.DivisionByZero, units.Arithmetic.divide.scalar(1, -0.0));
    try std.testing.expectError(error.DivisionByZero, units.Arithmetic.remainder.scalar(1, 0));
    try std.testing.expectError(error.NonFinite, units.Arithmetic.multiply.scalar(1e308, 2));
    try std.testing.expectError(error.NonFinite, units.Arithmetic.power.scalar(-1, 0.5));
}

test "vector arithmetic checks new results and preserves component error order" {
    const t = std.testing;
    const x: Value = .{ .vec3 = .{ .x = 1, .y = 2, .z = 1e308 } };
    const y: Value = .{ .vec2 = .{ .x = 1, .y = std.math.nan(f64) } };
    const zero: Value = .{ .number = -0.0 };
    try t.expectError(error.NonFinite, negate(y));
    try t.expectError(error.NonFinite, valueArithmetic(.multiply, y, zero));
    try t.expectError(error.DivisionByZero, valueArithmetic(.divide, y, zero));
    try t.expectError(error.NonFinite, valueArithmetic(.multiply, .{ .number = std.math.nan(f64) }, x));
    for ([_]Inputs{ .finite, .unchecked }) |inputs| {
        try t.expectError(error.NonFinite, arithmetic(.multiply, x, .{ .int = 2 }, inputs));
        try t.expectError(error.NonFinite, arithmetic(.add, x, x, inputs));
        try t.expectError(error.DivisionByZero, arithmetic(.divide, x, zero, inputs));
        try t.expectEqual(x, try arithmetic(.divide, x, .{ .number = 1 }, inputs));
    }
}

test "shared dimensional arithmetic retains vectors quantities and unit ratios" {
    const centimetre: Value = .{ .quantity = try units.applyUnit(1, .cm) };
    const millimetre: Value = .{ .quantity = try units.applyUnit(1, .mm) };
    try std.testing.expectEqual(@as(f64, 10), (try valueArithmetic(.divide, centimetre, millimetre)).number);
    const vector = (try makeVector(2, .{ .{ .int = 0 }, centimetre }, .unchecked)).vec2;
    try std.testing.expect(vector.dimension.eql(.distance));
    const scaled = (try valueArithmetic(.multiply, .{ .vec2 = vector }, centimetre)).vec2;
    try std.testing.expectEqual(units.Dimension{ .length = 2 }, scaled.dimension);
    try std.testing.expectEqual(@as(f64, 100), scaled.y);
    const normalized = (try valueArithmetic(.divide, .{ .vec2 = vector }, centimetre)).vec2;
    try std.testing.expect(normalized.dimension.eql(.scalar));
    try std.testing.expectEqual(@as(f64, 1), normalized.y);
    try std.testing.expectError(error.DimensionMismatch, makeVector(2, .{ .{ .int = 1 }, centimetre }, .unchecked));
    try std.testing.expectError(error.DimensionMismatch, valueArithmetic(.add, centimetre, .{ .int = 1 }));
    try std.testing.expectError(error.DivisionByZero, valueArithmetic(.divide, centimetre, .{ .int = 0 }));
}

test "extrema keep exact integer order and the first operand on ties" {
    const t = std.testing;
    const x: Value = .{ .int = 9007199254740992 };
    const y: Value = .{ .int = 9007199254740993 };
    const real: Value = .{ .number = 9007199254740992.0 };
    try t.expectEqual(y.int, (try extremum(.max, x, y, .unchecked)).int);
    try t.expectEqual(x.int, (try extremum(.min, y, x, .unchecked)).int);
    try t.expectEqual(real.number, (try extremum(.min, y, real, .unchecked)).number);
    try t.expectEqual(x.int, (try extremum(.max, x, real, .unchecked)).int);
    try t.expectEqual(real.number, (try extremum(.max, real, x, .unchecked)).number);
    try t.expectError(error.TypeMismatch, extremum(.min, .{ .string = "a" }, .{ .string = "b" }, .unchecked));
    try t.expectError(error.NonFinite, extremum(.max, y, .{ .number = std.math.nan(f64) }, .unchecked));
    try t.expectError(error.DimensionMismatch, extremum(.min, x, .{ .quantity = .{ .value = 1, .dimension = .distance } }, .unchecked));
}
