//! Unary and binary operators, and the dimension and operand-type rules.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Span = source.Span;
const units = @import("../../drawing/units.zig");
const expressions = @import("expressions.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const ungroup = ast.ungroup;

pub const NarrowFact = struct { key: Context.NarrowKey, kind: Type };
pub const ConditionFacts = struct {
    when_true: []const NarrowFact = &.{},
    when_false: []const NarrowFact = &.{},
};

pub fn applyFacts(context: *Context, facts: []const NarrowFact) !void {
    for (facts) |fact| try context.narrowed.put(context.compiler.build.syntax_allocator, fact.key, fact.kind);
}

fn combineFacts(allocator: std.mem.Allocator, a: []const NarrowFact, b: []const NarrowFact, keep_globals_from_a: bool) ![]const NarrowFact {
    var list: std.ArrayList(NarrowFact) = .empty;
    for (a) |fact| if (fact.key.local or keep_globals_from_a) try list.append(allocator, fact);
    for (b) |fact| try list.append(allocator, fact);
    return list.items;
}

fn exprMayMutateGlobals(expression_: *const ast.Expr) bool {
    var visitor = struct {
        mutates: bool = false,
        pub fn enter(self: *@This(), node: ast.Node) !bool {
            if (self.mutates) return false;
            switch (node) {
                .expression => |expr| switch (expr.value) {
                    .call, .mixfix_call, .expansion, .block => {
                        self.mutates = true;
                        return false;
                    },
                    else => {},
                },
                .statement => {
                    self.mutates = true;
                    return false;
                },
            }
            return true;
        }
    }{};
    ast.walk(&visitor, .{ .expression = @constCast(expression_) }) catch return true;
    return visitor.mutates;
}

pub fn extractFacts(self: *Compiler, context: *Context, expression_: *ast.Expr) !ConditionFacts {
    const expr = ungroup(expression_);
    const alloc = self.build.syntax_allocator;
    switch (expr.value) {
        .unary => |unary| if (unary.op == .logical_not) {
            const inner = try extractFacts(self, context, unary.operand);
            return .{ .when_true = inner.when_false, .when_false = inner.when_true };
        },
        .binary => |binary_| switch (binary_.op) {
            .equal, .not_equal => {
                const left = ungroup(binary_.left);
                const right = ungroup(binary_.right);
                const candidate = if (left.value == .name and right.value == .none) left else if (right.value == .name and left.value == .none) right else return .{};
                const binding = context.resolve(candidate.value.name, candidate.span) orelse return .{};
                if (binding.local and candidate.span.start < binding.symbol.available_after) return .{};
                if (!binding.symbol.kind.isOptional()) return .{};
                const items = try alloc.dupe(NarrowFact, &.{.{ .key = Context.narrowKey(binding), .kind = binding.symbol.kind.unwrap() }});
                return if (binary_.op == .not_equal) .{ .when_true = items } else .{ .when_false = items };
            },
            .logical_and => {
                const left_facts = try extractFacts(self, context, binary_.left);
                const right_facts = try extractFacts(self, context, binary_.right);
                return .{ .when_true = try combineFacts(alloc, left_facts.when_true, right_facts.when_true, !exprMayMutateGlobals(binary_.right)) };
            },
            .logical_or => {
                const left_facts = try extractFacts(self, context, binary_.left);
                const right_facts = try extractFacts(self, context, binary_.right);
                return .{ .when_false = try combineFacts(alloc, left_facts.when_false, right_facts.when_false, !exprMayMutateGlobals(binary_.right)) };
            },
            else => {},
        },
        else => {},
    }
    return .{};
}

/// Unary and binary operators, `and`/`or`/`??` short-circuiting.
pub fn compileOperator(self: *Compiler, context: *Context, expression_: *ast.Expr) anyerror!Type {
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
                    if (!kind.isVector() and kind != .variable and kind != .linear) try self.require(.scalar, kind, span);
                    _ = try context.emit(if (unary.op == .negate) .negate else .positive, 0, 0, span);
                    return if (unary.op == .negate and kind == .variable) .linear else kind;
                },
            }
        },
        .binary => |binary_| {
            const left = try expressions.compileExpression(self, context, binary_.left);
            if (binary_.op == .coalesce) {
                _ = try context.emit(.duplicate, 0, 0, span);
                try context.constant(.none, span);
                _ = try context.emit(.equal, 0, 0, span);
                const skip = try context.emit(.jump_if_false, 0, 0, span);
                _ = try context.emit(.pop, 0, 0, span);
                const right = try expressions.compileExpression(self, context, binary_.right);
                try context.patch(skip, context.code.items.len);
                return coalesceType(self, left, right, span);
            }
            if (binary_.op == .logical_and or binary_.op == .logical_or) {
                try self.require(.boolean, left, binary_.left.span);
                _ = try context.emit(.duplicate, 0, 0, span);
                if (binary_.op == .logical_or) _ = try context.emit(.logical_not, 0, 0, span);
                const skip = try context.emit(.jump_if_false, 0, 0, span);
                _ = try context.emit(.pop, 0, 0, span);
                const saved = try context.cloneNarrowings();
                const left_facts = try extractFacts(self, context, binary_.left);
                try applyFacts(context, if (binary_.op == .logical_and) left_facts.when_true else left_facts.when_false);
                const right_kind = try expressions.compileExpression(self, context, binary_.right);
                context.narrowed = saved;
                try self.require(.boolean, right_kind, binary_.right.span);
                try context.patch(skip, context.code.items.len);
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
        const left_dimension = scalarDimension(left);
        const right_dimension = scalarDimension(right);
        if (left_dimension != null and right_dimension != null) {
            const a = left_dimension.?;
            const b = right_dimension.?;
            if (comparison or operation == .add or operation == .subtract or operation == .remainder) {
                if (!a.eql(b)) return self.fail(span, "incompatible dimensions: {s} and {s}", .{ self.typeName(left), self.typeName(right) });
            }
            if (comparison) return .boolean;
            if (!a.eql(.scalar) or !b.eql(.scalar)) {
                return switch (operation) {
                    .add, .subtract, .remainder => dimensionType(a),
                    .multiply, .divide => dimensionType(try a.combine(b, operation == .divide)),
                    .power => if (b.eql(.scalar)) .scalar else self.fail(span, "an exponent must be dimensionless", .{}),
                    else => unreachable,
                };
            }
        } else return if (comparison) .boolean else .scalar;
    }
    if (operation == .equal or operation == .not_equal) return .boolean;
    if (operation == .less or operation == .less_equal or operation == .greater or operation == .greater_equal) {
        if ((left == .string or left == .any) and (right == .string or right == .any)) return .boolean;
        if ((left == .any and right.isScalar()) or (right == .any and left.isScalar())) return .boolean;
        try self.require(.number, left, span);
        try self.require(.number, right, span);
        return .boolean;
    }
    if (left == .any or right == .any) return .any;
    const left_number = left == .int or left == .number;
    const right_number = right == .int or right == .number;
    if (left_number and right_number) return if (operation == .divide or operation == .power or left == .number or right == .number) .number else .int;
    if (operation == .add and left == .string and right == .string) return .string;
    if ((operation == .add or operation == .subtract) and left.isVector() and left == right) return left;
    if ((operation == .multiply or operation == .divide) and left.isVector() and right.isScalar()) return left;
    if (operation == .multiply and left.isScalar() and right.isVector()) return right;
    const left_linear = left == .variable or left == .linear;
    const right_linear = right == .variable or right == .linear;
    if ((operation == .add or operation == .subtract) and (left_linear or left_number) and (right_linear or right_number)) return .linear;
    if ((operation == .multiply and ((left_linear and right_number) or (left_number and right_linear))) or (operation == .divide and left_linear and right_number)) return .linear;
    return self.fail(span, "operator {s} does not accept {s} and {s}", .{ @tagName(operation), self.typeName(left), self.typeName(right) });
}

fn commonNonOptional(a: Type, b: Type) ?Type {
    if (a == b) return a;
    if ((a == .number and b == .int) or (a == .int and b == .number)) return .number;
    if ((a == .object and b == .picture) or (a == .picture and b == .object)) return .object;
    if (a == .path_or_shape and (b == .path or b == .shape)) return .path_or_shape;
    if (b == .path_or_shape and (a == .path or a == .shape)) return .path_or_shape;
    if (a == .paint and (b == .color or b == .gradient)) return .paint;
    if (b == .paint and (a == .color or a == .gradient)) return .paint;
    if (a == .quantity and (b == .length or b == .angle)) return .quantity;
    if (b == .quantity and (a == .length or a == .angle)) return .quantity;
    if (a == .scalar and b.isScalar()) return .scalar;
    if (b == .scalar and a.isScalar()) return .scalar;
    return null;
}

pub fn coalesceType(self: *Compiler, left: Type, right: Type, span: Span) !Type {
    if (!left.isOptional() and left != .none and left != .any)
        return self.fail(span, "operator '??' expects an optional left operand, found {s}", .{self.typeName(left)});
    if (left == .none) return right;
    if (left == .any) return .any;
    if (right == .any) return .any;
    if (right == .none) return left;
    const base_left = left.unwrap();
    if (right.isOptional()) {
        const common = commonNonOptional(base_left, right.unwrap()) orelse
            return self.fail(span, "operator '??' cannot combine {s} and {s}", .{ self.typeName(left), self.typeName(right) });
        return common.optional();
    }
    return commonNonOptional(base_left, right) orelse
        return self.fail(span, "operator '??' cannot combine {s} and {s}", .{ self.typeName(left), self.typeName(right) });
}

pub fn joinOptional(a: Type, b: Type) Type {
    if (a == b) return a;
    if (a == .any or b == .any) return .any;
    if (a == .none) return if (b.isOptional() or b == .unit) b else b.optional();
    if (b == .none) return if (a.isOptional() or a == .unit) a else a.optional();
    const optional = a.isOptional() or b.isOptional();
    const left = if (a.isOptional()) a.unwrap() else a;
    const right = if (b.isOptional()) b.unwrap() else b;
    const common = commonNonOptional(left, right) orelse return .any;
    return if (optional and common != .unit) common.optional() else common;
}

pub fn scalarDimension(kind: Type) ?units.Dimension {
    return switch (kind) {
        .int, .number => .scalar,
        .length => .distance,
        .angle => .rotation,
        else => null,
    };
}

fn dimensionType(dimension: units.Dimension) Type {
    if (dimension.eql(.scalar)) return .number;
    if (dimension.eql(.distance)) return .length;
    if (dimension.eql(.rotation)) return .angle;
    return .quantity;
}
