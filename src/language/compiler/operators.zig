//! Unary and binary operators, and the dimension and operand-type rules.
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
const evaluation = @import("evaluation.zig");
const isReal = @import("inference.zig").isReal;

const condition_type = bc.Op.jump_if_false.fixedInput(0);

/// Short circuits lower to branches; all other operators use the opcode
/// with their name. Its contract may already establish the result.
fn opcode(op: anytype) ?bc.Op {
    return switch (op) {
        inline else => |tag| if (@hasField(bc.Op, @tagName(tag))) @field(bc.Op, @tagName(tag)) else null,
    };
}

pub fn fixedResult(expr: *ast.Expr) ?Type {
    if (@import("../precedence.zig").hasCustom(expr)) return null;
    const op = switch (expr.value) {
        .unary => |u| opcode(u.op).?,
        .binary => |b| opcode(b.op) orelse return if (b.op == .coalesce) null else condition_type,
        else => return null,
    };
    const contract = op.contract();
    return if (contract.outputs == .fixed) contract.fixedResult() else null;
}

/// Unary and binary operators, `and`/`or`/`??` short-circuiting.
pub fn compileOperator(self: *Compiler, context: *Context, expression_: *ast.Expr, expected: ?Type) anyerror!Context.Ref {
    const span = expression_.span;
    switch (expression_.value) {
        .unary => |unary| {
            if (evaluation.signedMinimum(unary)) |minimum| return context.constant(minimum, span);
            const operand = try expressions.compileExpression(self, context, unary.operand);
            const kind = operand.kind;
            switch (unary.op) {
                .logical_not => {
                    try self.require(bc.Op.logical_not.fixedInput(0), kind, span);
                    var result = try context.fixed(.{ .op = .logical_not }, operand.window(), span);
                    if (operand.facts) |facts| result.facts = try facts.invert(context.localAllocator());
                    return result;
                },
                .positive, .negate => {
                    if (!kind.isVector() and !kind.is(.variable) and !kind.is(.linear) and !kind.is(.expr)) try self.require(.scalar, kind, span);
                    const op = opcode(unary.op).?;
                    var result = try context.define(.{ .op = op }, operand.window(), if (op == .negate and kind.is(.variable)) .linear else kind, span);
                    result.real = isReal(context, operand);
                    result.refinement = operand.refinement;
                    return result;
                },
            }
        },
        .binary => |binary_| {
            const op = opcode(binary_.op) orelse return shortCircuit(self, context, expression_, expected);
            const left = try expressions.compileExpression(self, context, binary_.left);
            const right = try expressions.compileExpression(self, context, binary_.right);
            var result = try binary(self, context, op, left, right, span);
            result.facts = try TypeEnv.comparison(context, op, binary_.left, binary_.right);
            return result;
        },
        else => unreachable,
    }
}

fn shortCircuit(self: *Compiler, context: *Context, expr: *ast.Expr, expected: ?Type) !Context.Ref {
    const pair = expr.value.binary;
    const span = expr.span;
    const coalesce = pair.op == .coalesce;
    const left_expected = if (coalesce and expected != null)
        (if (expected.?.isOptional()) expected else expected.?.optionalOf())
    else
        null;
    const left = try expressions.compileExpressionWithExpected(self, context, pair.left, left_expected);
    if (coalesce) {
        if (!left.kind.isOptional() and !left.kind.is(.none) and !left.kind.is(.any))
            return self.fail(span, "operator '??' expects an optional left operand, found {f}", .{self.fmtType(left.kind)});
    } else try self.require(condition_type, left.kind, pair.left.span);

    // Evaluate once. One result reaches the join on the skipped edge, the
    // other is consumed by the test. Only fallthrough replaces the former.
    const copies = try context.emit(.{ .op = .duplicate }, left.window(), span);
    const retained = copies.at(0, left.kind);
    const test_value = copies.at(1, left.kind);
    const condition = switch (pair.op) {
        .coalesce => try context.fixed(.{ .op = .equal }, .of(&.{ test_value, try context.constant(.none, span) }), span),
        .logical_or => try context.fixed(.{ .op = .logical_not }, test_value.window(), span),
        .logical_and => test_value,
        else => unreachable,
    };
    const skip = try context.effect(.{ .op = .jump_if_false }, condition.window(), span);
    _ = try context.effect(.{ .op = .pop }, retained.window(), span);
    const alloc = context.localAllocator();
    var before_right = try context.type_env.snapshot(alloc);
    const when = pair.op == .logical_and;
    try context.type_env.apply(alloc, if (coalesce) null else left.facts, when);
    const right_expected: ?Type = if (coalesce) expected orelse if (left.kind.isOptional()) left.kind.unwrap() else null else null;
    const right = try expressions.compileExpressionWithExpected(self, context, pair.right, right_expected);
    const facts = if (coalesce) null else try context.type_env.afterRight(alloc, left.facts, right.facts, when);
    try TypeEnv.retain(alloc, &before_right, context.type_env.narrowed);
    try context.type_env.restore(alloc, before_right);
    if (!coalesce) try self.require(condition_type, right.kind, pair.right.span);
    try context.patch(skip, context.code.len);
    var joined = if (coalesce) blk: {
        if (left.kind.is(.none)) return right;
        const a = left.observed();
        const b = right.observed();
        const observed = function_types.coalesceType(self.build.function_types.items, a, b, expected) orelse
            return self.fail(span, "operator '??' cannot combine {f} and {f}", .{ self.fmtType(a), self.fmtType(b) });
        const result = if (left.refinement == .unknown and right.refinement == .unknown)
            observed
        else
            Type.coalesce(left.kind, right.kind).?;
        var present = retained.as(left.kind.unwrap());
        present.refinement = left.refinement;
        break :blk present.join(right, result);
    } else retained.join(right, condition_type);
    joined.facts = facts;
    return joined;
}

pub fn binary(self: *Compiler, context: *Context, op: bc.Op, left: Context.Ref, right: Context.Ref, span: Span) !Context.Ref {
    const a = left.observed();
    const b = right.observed();
    const observed = try binaryType(self, op, a, b, span);
    // Unknown input dimensions give the binding a general scalar type
    // even if the operation itself can only succeed in a particular unit.
    const kind: Type = if (observed.isScalar() and (left.kind.scalarDimension() == null or right.kind.scalarDimension() == null)) .scalar else observed;
    var result = try context.define(.{ .op = op }, .of(&.{ left, right }), kind, span);
    if (!observed.eql(kind)) {
        const exact = if (observed.is(.number))
            op == .divide or op == .power or isReal(context, left) or isReal(context, right)
        else
            a.scalarDimension() != null and b.scalarDimension() != null;
        result.refinement = if (exact)
            .{ .exact = observed.builtinKind().? }
        else
            .dimension(observed);
    }
    result.real = kind.is(.number) and (isReal(context, left) or isReal(context, right));
    return result;
}

pub fn binaryType(self: *Compiler, operation: bc.Op, left: Type, right: Type, span: Span) !Type {
    if (right.isScalar() and (left.isScalar() or (operation == .power and left.is(.expr)))) {
        return @import("../numeric.zig").scalarBinaryType(operation, left, right) catch |err| switch (err) {
            error.DimensionMismatch => if (operation == .power)
                self.fail(span, "an exponent must be dimensionless", .{})
            else
                self.incompatibleDimensions(span, left, right),
            else => err,
        };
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
