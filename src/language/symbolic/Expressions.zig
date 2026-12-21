//! Symbolic scalar operations on a single independent variable. Literal
//! calculations use the VM's arithmetic. Expressions are built in instruction
//! order and may restrict the domain on which the next instruction is valid.
const std = @import("std");
const bc = @import("../bytecode.zig");
const numeric = @import("../numeric.zig");
const expr = @import("../../drawing/expr.zig");
const Interval = expr.partition.Interval;
const Expressions = @This();

arena: std.mem.Allocator,
builder: expr.Builder,
variable: expr.Id,
// Polynomial extraction preserves the whole formula without inspecting
// floating values on the input interval. Only real execution splits it.
solver: ?*expr.Solver,

/// The stack holds scalar literals or references into the common DAG.
/// Neither VM handles nor lists of regions are live across instructions.
pub const Value = union(enum) {
    unset,
    int: i64,
    number: f64,
    boolean: bool,
    scalar: expr.Id,

    pub fn literal(v: bc.Value) !Value {
        return switch (v) {
            inline .int, .number, .boolean => |n, tag| @unionInit(Value, @tagName(tag), n),
            else => error.Unsupported,
        };
    }

    fn concrete(self: Value) bc.Value {
        return switch (self) {
            inline .int, .number, .boolean => |n, tag| @unionInit(bc.Value, @tagName(tag), n),
            .scalar, .unset => unreachable,
        };
    }

    pub fn resolved(part: expr.Solver.Region) Value {
        return switch (part.result) {
            .truth => |flag| .{ .boolean = flag },
            .value => |v| switch (v) {
                .ref => |id| .{ .scalar = id },
                .integer => |i| .{ .int = i },
                .quantity => |q| .{ .number = q.value },
            },
        };
    }

    pub fn operand(self: Value) !expr.Operand {
        return switch (self) {
            .int, .number => self.concrete().expressionOperand(),
            .scalar => |id| .{ .ref = id },
            else => error.Unsupported,
        };
    }

    pub fn store(self: Value, expected: bc.Type) !Value {
        const actual: bc.Type = switch (self) {
            .int => .int,
            .number, .scalar => .number,
            .boolean => .boolean,
            .unset => return error.Unsupported,
        };
        if (!expected.accepts(actual)) return error.Unsupported;
        if (!expected.convertsOnStore(actual)) return self;
        if (!expected.unwrap().is(.number)) return error.Unsupported;
        return .{ .number = @floatFromInt(self.int) };
    }

    pub fn truth(self: Value) !bool {
        if (self != .boolean) return error.Unsupported;
        return self.boolean;
    }
};

/// A split supplies one value per surviving connected interval. An empty
/// split terminates this path. Most operations produce one value directly.
pub const Outcome = union(enum) {
    value: Value,
    regions: []const expr.Solver.Region,

    fn literal(v: bc.Value) !Outcome {
        return .{ .value = try Value.literal(v) };
    }

    fn scalar(id: expr.Id) Outcome {
        return .{ .value = .{ .scalar = id } };
    }
};

pub fn init(arena: std.mem.Allocator, max_nodes: u32, solver: ?*expr.Solver) !Expressions {
    var builder: expr.Builder = .{ .max_nodes = max_nodes };
    const variable = try builder.symbol(arena, .scalar);
    return .{ .arena = arena, .builder = builder, .variable = variable, .solver = solver };
}

pub fn unary(self: *Expressions, op: bc.types.units.Unary, arg: Value, d: Interval) !Outcome {
    if (arg != .scalar) {
        _ = try arg.operand();
        if (op == .negate) return .literal(try numeric.negate(arg.concrete()));
        return .literal(bc.types.fromQuantity(try op.apply(try bc.types.asQuantity(arg.concrete()))));
    }
    if (op == .negate) return .scalar(try self.builder.unary(self.arena, op, arg.scalar));
    const solver = self.solver orelse return error.Unsupported;
    return switch (op) {
        .sin, .cos => .scalar(try self.builder.unary(self.arena, op, arg.scalar)),
        else => .{ .regions = try solver.unary(&self.builder, self.variable, op, arg.scalar, d) },
    };
}

pub fn extremum(self: *Expressions, kind: expr.Extremum, lhs: Value, rhs: Value, d: Interval) !Outcome {
    if (lhs != .scalar and rhs != .scalar) return .literal(try numeric.extremum(kind, lhs.concrete(), rhs.concrete()));
    const solver = self.solver orelse return error.Unsupported;
    return .{ .regions = try solver.extremum(&self.builder, self.variable, kind, try lhs.operand(), try rhs.operand(), d) };
}

pub fn binary(self: *Expressions, op: bc.Op, lhs: Value, rhs: Value, d: Interval) !Outcome {
    const known = lhs != .scalar and rhs != .scalar;
    if (numeric.arithmeticOp(op)) |arithmetic| {
        if (known) return .literal(try numeric.valueArithmetic(op, lhs.concrete(), rhs.concrete()));
        const a = try lhs.operand();
        const b = try rhs.operand();
        const solver = self.solver orelse return .scalar(try self.builder.binary(self.arena, arithmetic, a, b));
        return switch (try solver.arithmetic(&self.builder, self.variable, arithmetic, a, b, d)) {
            .scalar => |id| .scalar(id),
            .regions => |parts| .{ .regions = parts },
        };
    }
    const comparison = numeric.comparisonOp(op) orelse return error.Unsupported;
    if (known) {
        const result = if (op == .equal or op == .not_equal)
            (try numeric.primitiveEqual(lhs.concrete(), rhs.concrete()) orelse return error.Unsupported) == (op == .equal)
        else
            comparison.matches(try numeric.compare(lhs.concrete(), rhs.concrete()));
        return .{ .value = .{ .boolean = result } };
    }
    const solver = self.solver orelse return error.Unsupported;
    return .{ .regions = try solver.solve(self.builder.program(), self.variable, try lhs.operand(), comparison, try rhs.operand(), d) };
}
