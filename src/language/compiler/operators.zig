//! Unary and binary operators, and the dimension and operand-type rules.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Span = source.Span;
const expressions = @import("expressions.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const TypeEnv = @import("TypeEnv.zig");
const function_types = @import("../function_types.zig");
const ungroup = ast.ungroup;

/// Unary and binary operators, `and`/`or`/`??` short-circuiting.
pub fn compileOperator(self: *Compiler, context: *Context, expression_: *ast.Expr, expected: ?Type) anyerror!Type {
    const span = expression_.span;
    switch (expression_.value) {
        .unary => |unary| {
            const literal = ungroup(unary.operand);
            if (unary.op == .negate and literal.value == .integer and literal.value.integer == @as(u64, 1) << 63) {
                try context.constant(.{ .int = std.math.minInt(i64) }, span);
                return .int;
            }
            const kind = try expressions.compileExpression(self, context, unary.operand);
            switch (unary.op) {
                .logical_not => {
                    try self.require(.boolean, kind, span);
                    _ = try context.emit(.logical_not, 0, 0, span);
                    return .boolean;
                },
                .positive, .negate => {
                    if (!kind.isVector() and !kind.is(.variable) and !kind.is(.linear) and !kind.is(.expr)) try self.require(.scalar, kind, span);
                    _ = try context.emit(if (unary.op == .negate) .negate else .positive, 0, 0, span);
                    return if (unary.op == .negate and kind.is(.variable)) .linear else kind;
                },
            }
        },
        .binary => |binary_| {
            if (binary_.op == .coalesce) {
                const left_expected: ?Type = if (expected) |e| (if (e.isOptional()) e else e.optionalOf()) else null;
                const left = try expressions.compileExpressionWithExpected(self, context, binary_.left, left_expected);
                if (!left.isOptional() and !left.is(.none) and !left.is(.any))
                    return self.fail(span, "operator '??' expects an optional left operand, found {f}", .{self.fmtType(left)});
                _ = try context.emit(.duplicate, 0, 0, span);
                try context.constant(.none, span);
                _ = try context.emit(.equal, 0, 0, span);
                const skip = try context.emit(.jump_if_false, 0, 0, span);
                _ = try context.emit(.pop, 0, 0, span);
                const alloc = self.build.syntax_allocator;
                const before_right = try context.type_env.snapshot(alloc);
                const right_expected: ?Type = expected orelse if (left.isOptional()) left.unwrap() else null;
                const right = try expressions.compileExpressionWithExpected(self, context, binary_.right, right_expected);
                context.type_env.restore(try TypeEnv.intersect(alloc, &.{ before_right, context.type_env.narrowed }));
                try context.patch(skip, context.code.len);
                return function_types.coalesceType(self.build.function_types.items, left, right, expected) orelse
                    return self.fail(span, "operator '??' cannot combine {f} and {f}", .{ self.fmtType(left), self.fmtType(right) });
            }
            const left = try expressions.compileExpression(self, context, binary_.left);
            if (binary_.op == .logical_and or binary_.op == .logical_or) {
                try self.require(.boolean, left, binary_.left.span);
                _ = try context.emit(.duplicate, 0, 0, span);
                if (binary_.op == .logical_or) _ = try context.emit(.logical_not, 0, 0, span);
                const skip = try context.emit(.jump_if_false, 0, 0, span);
                _ = try context.emit(.pop, 0, 0, span);
                const alloc = self.build.syntax_allocator;
                const before_right = try context.type_env.snapshot(alloc);
                const left_facts = try TypeEnv.extractFacts(self, context, binary_.left);
                try context.type_env.apply(alloc, if (binary_.op == .logical_and) left_facts.when_true else left_facts.when_false);
                const right_kind = try expressions.compileExpression(self, context, binary_.right);
                context.type_env.restore(try TypeEnv.intersect(alloc, &.{ before_right, context.type_env.narrowed }));
                try self.require(.boolean, right_kind, binary_.right.span);
                try context.patch(skip, context.code.len);
                return .boolean;
            }
            const right = try expressions.compileExpression(self, context, binary_.right);
            const result = try binaryType(self, binary_.op, left, right, span);
            _ = try context.emit(switch (binary_.op) {
                .add => .add,
                .subtract => .subtract,
                .multiply => .multiply,
                .divide => .divide,
                .remainder => .remainder,
                .power => .power,
                .equal => .equal,
                .not_equal => .not_equal,
                .less => .less,
                .less_equal => .less_equal,
                .greater => .greater,
                .greater_equal => .greater_equal,
                .logical_and, .logical_or, .coalesce => unreachable,
            }, 0, 0, span);
            return result;
        },
        else => unreachable,
    }
}

pub fn binaryType(self: *Compiler, operation: ast.Binary, left: Type, right: Type, span: Span) !Type {
    const comparison = switch (operation) {
        .equal, .not_equal, .less, .less_equal, .greater, .greater_equal => true,
        else => false,
    };
    if (left.isScalar() and right.isScalar()) {
        const left_dimension = left.scalarDimension();
        const right_dimension = right.scalarDimension();
        if (left_dimension != null and right_dimension != null) {
            const a = left_dimension.?;
            const b = right_dimension.?;
            if (comparison) {
                if (!a.eql(b)) return self.fail(span, "incompatible dimensions: {f} and {f}", .{ self.fmtType(left), self.fmtType(right) });
                return .boolean;
            }
            if (!a.eql(.scalar) or !b.eql(.scalar)) {
                const op = @import("../numeric.zig").arithmeticOp(operation).?;
                const dimension = op.resultDimension(a, b) catch |err| switch (err) {
                    error.DimensionMismatch => return if (op == .power)
                        self.fail(span, "an exponent must be dimensionless", .{})
                    else
                        self.fail(span, "incompatible dimensions: {f} and {f}", .{ self.fmtType(left), self.fmtType(right) }),
                    else => return err,
                };
                return Type.fromDimension(dimension orelse return .scalar);
            }
        } else return if (comparison) .boolean else .scalar;
    }
    if (operation == .equal or operation == .not_equal) return .boolean;
    if (operation == .less or operation == .less_equal or operation == .greater or operation == .greater_equal) {
        if ((left.is(.string) or left.is(.any)) and (right.is(.string) or right.is(.any))) return .boolean;
        if ((left.is(.any) and right.isScalar()) or (right.is(.any) and left.isScalar())) return .boolean;
        try self.require(.number, left, span);
        try self.require(.number, right, span);
        return .boolean;
    }
    if (left.is(.any) or right.is(.any)) return .any;
    if (left.is(.expr) or right.is(.expr)) {
        const other = if (left.is(.expr)) right else left;
        if (other.is(.expr) or other.isScalar()) return .expr;
        return self.fail(span, "symbolic arithmetic expects expr or a scalar, found {f}", .{self.fmtType(other)});
    }
    const left_number = left.is(.int) or left.is(.number);
    const right_number = right.is(.int) or right.is(.number);
    if (left_number and right_number) return if (operation == .divide or operation == .power or left.is(.number) or right.is(.number)) .number else .int;
    if (operation == .add and left.is(.string) and right.is(.string)) return .string;
    if ((operation == .add or operation == .subtract) and left.isVector() and left.eql(right)) return left;
    if ((operation == .multiply or operation == .divide) and left.isVector() and right.isScalar()) return left;
    if (operation == .multiply and left.isScalar() and right.isVector()) return right;
    const left_linear = left.is(.variable) or left.is(.linear);
    const right_linear = right.is(.variable) or right.is(.linear);
    if ((operation == .add or operation == .subtract) and (left_linear or left_number) and (right_linear or right_number)) return .linear;
    if ((operation == .multiply and ((left_linear and right_number) or (left_number and right_linear))) or (operation == .divide and left_linear and right_number)) return .linear;
    return self.fail(span, "operator {s} does not accept {f} and {f}", .{ @tagName(operation), self.fmtType(left), self.fmtType(right) });
}
