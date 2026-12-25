//! Record type inference for member navigation and completion.
const std = @import("std");
const ast = @import("../../language/ast.zig");
const ModuleGraph = @import("../../language/ModuleGraph.zig");
const definition = @import("../definition.zig");
const Query = @import("Query.zig");
const under_cursor = @import("cursor.zig");
const ungroup = ast.ungroup;
const SyntaxAt = under_cursor.SyntaxAt;
const Target = definition.Target;

const RecordTarget = struct { unit: *const ModuleGraph.Unit, statement: *const ast.Stmt };

fn recordNamed(self: Query, name: []const u8, offset: usize) ?RecordTarget {
    return recordAt(self.typeTarget(name, offset) orelse return null);
}

fn recordForAnnotation(self: Query, annotation: ast.Annotation) ?RecordTarget {
    if (annotation.optional) return null;
    const raw_name = annotation.namedType() orelse return null;
    return recordNamed(self, raw_name, annotation.span.start);
}

/// Navigation follows explicit annotations, aliases and declared function
/// results. Unknown dynamic values deliberately have no fabricated fields.
pub fn recordForExpression(self: Query, expr_: *const ast.Expr, depth: usize) ?RecordTarget {
    if (depth > 32) return null;
    const expr = ungroup(expr_);
    switch (expr.value) {
        .call => |call| {
            const target = self.callTarget(expr) orelse return null;
            if (target.native != null) return null;
            if (recordAt(target)) |record| return record;
            if (Query.statementForTarget(target)) |statement| if (statement.value == .function)
                if (statement.value.function.result) |annotation_| {
                    if (annotation_.value == .type_of and !annotation_.optional) {
                        if (typeOfCallArg(self, statement.value.function.params, call, annotation_.value.type_of)) |arg| {
                            return recordForExpression(self, arg, depth + 1);
                        }
                    }
                    return recordForAnnotation(self.inUnit(target.unit), annotation_);
                };
        },
        .binary => |binary| {
            if (binary.op == .coalesce) return recordForExpression(self, binary.right, depth + 1);
        },
        .name => |name| {
            const target = self.named(name, expr.span.start, .value) orelse return null;
            if (target.native != null) return null;
            return recordForBinding(self.inUnit(target.unit), target.span, depth + 1);
        },
        .member => |member_| {
            const object = ungroup(member_.object);
            if (self.namespaceReceiver(object)) |id| {
                const target = self.public(id, member_.name) orelse return null;
                return recordForBinding(self.inUnit(target.unit), target.span, depth + 1);
            }
            const parent = recordForExpression(self, member_.object, depth + 1) orelse return null;
            for (parent.statement.value.structure.fields) |field| if (std.mem.eql(u8, field.name, member_.name))
                return recordForAnnotation(self.inUnit(parent.unit), field.annotation);
        },
        .block => |body| if (body.len != 0 and body[body.len - 1].value == .expression)
            return recordForExpression(self, body[body.len - 1].value.expression, depth + 1),
        .conditional => |cond| if (cond.otherwise) |otherwise| {
            for (cond.branches) |branch| if (branch.body.len != 0 and branch.body[branch.body.len - 1].value == .expression)
                if (recordForExpression(self, branch.body[branch.body.len - 1].value.expression, depth + 1)) |found| return found;
            if (otherwise.len != 0 and otherwise[otherwise.len - 1].value == .expression)
                return recordForExpression(self, otherwise[otherwise.len - 1].value.expression, depth + 1);
        },
        else => {},
    }
    return null;
}

fn typeOfCallArg(
    self: Query,
    params: []const ast.Parameter,
    call: @FieldType(@FieldType(ast.Expr, "value"), "call"),
    type_expr: *const ast.Expr,
) ?*const ast.Expr {
    const inner = ungroup(type_expr);
    if (inner.value != .name) return null;
    const param_name = inner.value.name;
    const skip: usize = if (call.dot and call.args.len != 0 and self.namespaceReceiver(ungroup(call.args[0])) != null) 1 else 0;
    const args = call.args[skip..];
    const labels = if (call.argument_names.len >= skip) call.argument_names[skip..] else &.{};
    var pos_index: usize = 0;
    for (params) |param| {
        if (param.variadic) continue;
        if (std.mem.eql(u8, param.name, param_name)) {
            if (param.named) {
                for (args, 0..) |arg, i| {
                    if (i < labels.len) if (labels[i]) |label| if (std.mem.eql(u8, label, param_name)) return arg;
                }
                return null;
            }
            var seen: usize = 0;
            for (args, 0..) |arg, i| {
                const is_named = i < labels.len and labels[i] != null;
                if (is_named) continue;
                if (seen == pos_index) return arg;
                seen += 1;
            }
            return null;
        }
        if (!param.named) pos_index += 1;
    }
    return null;
}

fn recordForBinding(self: Query, span: ast.Span, depth: usize) ?RecordTarget {
    if (SyntaxAt.find(self.unit.script.statements, span).statement) |statement| {
        switch (statement.value) {
            .assignment => |assignment| {
                if (assignment.annotation) |annotation_| return recordForAnnotation(self, annotation_);
                return recordForExpression(self, assignment.value, depth + 1);
            },
            .exported => |exported| if (exported.value) |value| return recordForExpression(self, value, depth + 1),
            .parameter => |parameter| {
                if (parameter.annotation) |annotation_| return recordForAnnotation(self, annotation_);
                if (parameter.default) |value| return recordForExpression(self, value, depth + 1);
            },
            inline .function, .expand_block => |function| {
                for (function.params) |parameter| if (parameter.span.start <= span.start and span.end <= parameter.span.end)
                    return if (parameter.annotation) |ann| recordForAnnotation(self, ann) else null;
            },
            else => {},
        }
    }
    return null;
}

pub fn recordAt(target: Target) ?RecordTarget {
    const statement = Query.statementForTarget(target) orelse return null;
    return if (statement.value == .structure) .{ .unit = target.unit, .statement = statement } else null;
}

pub fn fieldTarget(record: RecordTarget, name: []const u8) ?Target {
    for (record.statement.value.structure.fields) |field| if (std.mem.eql(u8, field.name, name))
        return .{ .unit = record.unit, .span = .{ .start = field.span.start, .end = field.span.start + field.name.len } };
    return null;
}
