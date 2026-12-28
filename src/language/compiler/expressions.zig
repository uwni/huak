//! Expressions: the dispatcher, literals, names, member, index and slice access, and path literals.
const std = @import("std");
const ast = @import("../ast.zig");
const ungroup = ast.ungroup;
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const Type = bc.Type;
const Value = bc.Value;
const Span = source.Span;
const precedence = @import("../precedence.zig");
const units = @import("drawing").units;
const operators = @import("operators.zig");
const evaluation = @import("evaluation.zig");
const calls = @import("calls.zig");
const function_values = @import("function_values.zig");
const statements = @import("statements.zig");
const blocks = @import("blocks.zig");
const control = @import("control.zig");
const typst = @import("typst.zig");
const modules = @import("modules.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");

pub fn compileExpression(self: *Compiler, context: *Context, expression_: *ast.Expr) anyerror!Context.Ref {
    return compileExpressionWithExpected(self, context, expression_, null);
}

/// Complete a declared result at the already paid expression boundary.
pub fn finishResult(context: *Context, result: Context.Ref, kind: Type, span: Span) !Context.Ref {
    const index = try context.immediate(context.code.len, .{ .declaration = .{ .kind = kind } }, span);
    var checked = try context.define(.{ .op = .finish_result, .a = index }, result.window(), kind, span);
    checked.facts = result.facts;
    return checked;
}

/// No binding derives its type from a predicate or discarded expression.
/// Its writes, calls and branch effects still participate in control flow.
pub fn compileForEffects(self: *Compiler, context: *Context, expr: *ast.Expr) anyerror!Context.Ref {
    const parent = context.suspendResult();
    defer parent.restore(context);
    context.demand = .effects;
    return compileExpression(self, context, expr);
}

pub fn compileExpressionWithExpected(self: *Compiler, context: *Context, expression_: *ast.Expr, expected: ?Type) anyerror!Context.Ref {
    const entry = context.next_slot;
    const loops = context.loops.items.len;
    const value = lower(self, context, expression_, expected) catch |err| {
        if (!self.deferScanError(err)) try context.deferDefault(err);
        context.next_slot = entry;
        context.loops.shrinkRetainingCapacity(loops);
        try context.type_env.invalidateGlobals(context);
        return (try context.constant(.unit, expression_.span)).as(.any);
    };
    // An effect projection retains callability, but defers the exact
    // signature to the binding or argument that consumes the value.
    if (context.effectsOnly() and value.kind.unwrap().is(.function)) {
        if (expected) |target| if (target.unwrap().functionIndex() != null)
            return value.as(if (value.kind.isOptional()) target else target.unwrap());
    }
    return value;
}

fn lower(self: *Compiler, context: *Context, expression_: *ast.Expr, expected: ?Type) anyerror!Context.Ref {
    try self.enterExpression(expression_.span);
    defer self.expression_depth -= 1;
    if (precedence.hasCustom(expression_))
        return compileExpressionWithExpected(self, context, try rebind(self, expression_), expected);
    const span = expression_.span;
    switch (expression_.value) {
        .grouped => |inner| return compileExpressionWithExpected(self, context, inner, expected),
        .mixfix_call, .path_join => unreachable,
        .path_literal => return compilePathLiteral(self, context, expression_),
        .cycle => return self.fail(span, "cycle is only valid at the end of a path literal", .{}),
        .integer, .float, .quantity, .boolean, .none, .string, .list, .dict, .vector => return compileLiteral(self, context, expression_),
        .comprehension => |comp| return control.compileComprehension(self, context, comp, span),
        .name => |name| return compileName(self, context, name, expected, span),
        .unary, .binary => return operators.compileOperator(self, context, expression_, expected),
        .call => |call| return calls.compileCallExpression(self, context, call, span),
        .index, .slice, .member => return compileAccess(self, context, expression_, expected),
        .expansion => |invocation| return blocks.compileExpansion(self, context, invocation, expected, span),
        .block => |body| return statements.compileBodyValue(self, context, body, expected, span),
        .conditional => |conditional| return control.compileConditional(self, context, conditional, expected, .value, span),
        .typst => |block| return typst.compileTypstBlock(self, context, block, span),
        .typst_module => |block| return typst.compileTypstModule(self, context, block, span, null),
        .typst_metrics => return typst.compileTypstMetrics(self, context, span),
    }
}

pub fn rebind(self: *Compiler, expression: *ast.Expr) !*ast.Expr {
    return precedence.resolve(self.build.syntax_allocator, &self.build.precedence, expression, self, self.diagnostic) catch |err| {
        if (self.diagnostic.*) |*detail| if (detail.fileName() == null) detail.setSource(self.environment.unit.name, self.environment.unit.source_text);
        return err;
    };
}

/// Literals: numbers, quantities, booleans, strings, lists, dictionaries and vectors.
fn compileLiteral(self: *Compiler, context: *Context, expression_: *ast.Expr) anyerror!Context.Ref {
    const span = expression_.span;
    switch (expression_.value) {
        .integer => |value| return context.constant(try evaluation.integer(self, value, span), span),
        .float => |value| return context.constant(.{ .number = value }, span),
        .quantity => |quantity| {
            const operand = try compileExpression(self, context, quantity.operand);
            try self.require(.scalar, operand.kind, quantity.operand.span);
            const unit = try context.constant(.{ .quantity = try units.applyUnit(1, quantity.unit) }, span);
            return operators.binary(self, context, .multiply, operand, unit, span);
        },
        .boolean => |value| return context.constant(.{ .boolean = value }, span),
        .none => return context.constant(.none, span),
        .string => |value| return context.stringLiteral(value, span),
        .list => |values| {
            var items = context.window();
            for (values) |value| items.append(try compileExpression(self, context, value));
            return context.fixed(.{ .op = .make_list, .a = items.len }, items, span);
        },
        .dict => |entries| {
            var items = context.window();
            for (entries) |entry| {
                items.append(try context.stringLiteral(entry.key, entry.span));
                items.append(try compileExpression(self, context, entry.value));
            }
            return context.fixed(.{ .op = .make_dict, .a = items.len / 2 }, items, span);
        },
        .vector => |v| {
            const ins: bc.Instruction = .{ .op = if (v.z == null) .make_vec2 else .make_vec3 };
            var inputs = context.window();
            const coordinates = [_]?*ast.Expr{ v.x, v.y, v.z };
            var dimension: ?units.Dimension = null;
            for (coordinates[0..ins.arity().?.consumed]) |coordinate| {
                const expr = coordinate.?;
                const component = try compileExpression(self, context, expr);
                try self.require(inputs.nextKind(ins), component.kind, expr.span);
                inputs.append(component);
                if (component.kind.scalarDimension()) |d| {
                    if (d.eql(.scalar) and zeroLiteral(expr)) continue;
                    if (dimension) |prior| if (!prior.eql(d))
                        return self.fail(span, "vector coordinates have incompatible dimensions", .{});
                    dimension = d;
                }
            }
            return context.fixed(ins, inputs, span);
        },
        else => unreachable,
    }
}

/// A name: a binding, a named constant, or a callable target as a function value.
fn compileName(self: *Compiler, context: *Context, name: []const u8, expected: ?Type, span: Span) anyerror!Context.Ref {
    if (try context.resolve(name, span)) |binding| return context.load(binding, span);
    if (modules.imported(self, name, span) != null) return self.fail(span, "module namespace '{s}' is not a readable value", .{name});
    if (namedConstant(name)) |value| return context.constant(value, span);
    const resolved = self.environment.unit.resolverAt(span.start).callable(self.environment.unit.scopeAt(span.start), name);
    if (!resolved.shadowed) if (modules.callTarget(self, name, resolved.member)) |target| {
        if (resolved.member) |member| if (member.module != self.environment.module_index) try context.checkImport(member.module, member.initializer, span);
        return function_values.functionValue(self, context, target, expected, span);
    };
    return self.fail(span, "unknown name '{s}'", .{name});
}

/// Index, slice and member access.
fn compileAccess(self: *Compiler, context: *Context, expression_: *ast.Expr, expected: ?Type) anyerror!Context.Ref {
    const span = expression_.span;
    switch (expression_.value) {
        .index => |index| {
            const object = try compileExpression(self, context, index.object);
            const key_type = @import("../TypeContract.zig").keyType(object.kind);
            if (key_type == null and !object.kind.is(.any)) return self.fail(index.object.span, "indexing requires a list or dictionary", .{});
            const key = try compileExpression(self, context, index.index);
            if (key_type) |expected_key| try self.require(expected_key, key.kind, index.index.span);
            return context.fixed(.{ .op = .index }, .of(&.{ object, key }), span);
        },
        .slice => |slice| {
            const endpoint: bc.Instruction.SliceEndpoint = if (slice.range.stop == null) .open else .explicit;
            const ins: bc.Instruction = .{ .op = .slice, .a = @backingInt(endpoint) };
            var inputs = context.window();
            const object = try compileExpression(self, context, slice.object);
            if (!inputs.nextKind(ins).accepts(object.kind)) return self.fail(slice.object.span, "slicing requires a list", .{});
            inputs.append(object);
            // Keep the established for-range operand order.
            const bounds = [_]?*ast.Expr{ slice.range.start, slice.range.stop, slice.range.step };
            for (bounds) |bound| {
                const expected_kind = inputs.nextKind(ins);
                const value = if (bound) |expr|
                    try compileExpression(self, context, expr)
                else
                    try context.constant(if (expected_kind.is(.unit)) .unit else .{ .int = 1 }, span);
                try self.require(expected_kind, value.kind, if (bound) |expr| expr.span else span);
                inputs.append(value);
            }
            return context.fixed(ins, inputs, span);
        },
        .member => |member| {
            if (ungroup(member.object).value == .name) {
                if (modules.defaultNamespace(self, context, ungroup(member.object).value.name, span)) |native| {
                    if (builtin.namespaceConstant(native, member.name)) |value| return context.constant(value, span);
                    if (builtin.namespaceLookup(native, member.name)) |signature| return function_values.functionValue(self, context, .{ .builtin = signature.id }, expected, span);
                    return self.fail(span, "{s} has no readable member '{s}'", .{ native.name(), member.name });
                }
            }
            if (modules.moduleExpression(self, member.object)) |module_index| {
                const exposed = try modules.importedExport(self, module_index, member.name, span);
                try context.checkImport(module_index, modules.moduleInitializer(self, member.object), span);
                if (exposed.target != .global) return function_values.functionValue(self, context, exposed.target, expected, span);
                return context.read(.global, exposed.target.global, self.build.types.items[exposed.target.global], span);
            }
            const object = try compileExpression(self, context, member.object);
            const field = try self.recordField(context, object.kind, member.name, span);
            const result: Type = if (field) |f| f.kind else if (object.kind.is(.any)) .any else object.kind.fieldType(member.name) orelse
                return self.fail(span, "{f} has no member '{s}'", .{ self.fmtType(object.kind), member.name });
            const name = try context.addConstant(.{ .string = if (field) |f| f.name else member.name }, span);
            return context.define(.{ .op = .field, .a = name, .b = if (field) |f| f.slot else 0 }, object.window(), result, span);
        },
        else => unreachable,
    }
}

fn compilePathLiteral(self: *Compiler, context: *Context, expression_: *ast.Expr) anyerror!Context.Ref {
    var points: std.ArrayList(*ast.Expr) = .empty;
    defer points.deinit(self.build.syntax_allocator);
    var joins: std.ArrayList(ast.PathJoin) = .empty;
    defer joins.deinit(self.build.syntax_allocator);
    var closed = false;
    try collectPathLiteral(self, expression_, &points, &joins, &closed, 0);
    if (points.items.len < 2) return self.fail(expression_.span, "a path literal needs at least two points", .{});
    var dimension: Type = .any;
    var items = context.window();
    for (points.items) |point_| {
        const actual = try compileExpression(self, context, point_);
        try self.require(if (dimension.is(.any)) .vector else dimension, actual.kind, point_.span);
        if (actual.kind.isVector()) dimension = actual.kind;
        items.append(actual);
    }
    const list = try context.fixed(.{ .op = .make_list, .a = items.len }, items, expression_.span);
    const closure = try context.constant(.{ .boolean = closed }, expression_.span);
    const segments = if (context.type_only)
        try context.read(.constant, 0, .list, expression_.span)
    else blk: {
        const values = try context.payloadAllocator().alloc(Value, joins.items.len);
        for (values, joins.items) |*value, join| value.* = .{ .string = @tagName(join) };
        break :blk try context.constant(bc.types.listView(values), expression_.span);
    };
    const result = @import("inference.zig").curveType(dimension) orelse Type.any;
    return context.define(.{ .op = .call_builtin, .a = @backingInt(builtin.Id.path), .b = 3 }, .of(&.{ list, closure, segments }), result, expression_.span);
}

fn collectPathLiteral(self: *Compiler, expression_: *ast.Expr, points: *std.ArrayList(*ast.Expr), joins: *std.ArrayList(ast.PathJoin), closed: *bool, depth: usize) anyerror!void {
    if (depth > ast.max_depth) return self.fail(expression_.span, "path literal exceeds compilation depth {d}", .{ast.max_depth});
    switch (expression_.value) {
        .path_literal => |join| {
            try collectPathLiteral(self, join.left, points, joins, closed, depth + 1);
            if (closed.*) return self.fail(join.left.span, "cycle must be the final endpoint of a path literal", .{});
            try joins.append(self.build.syntax_allocator, join.kind);
            try collectPathLiteral(self, join.right, points, joins, closed, depth + 1);
        },
        .cycle => {
            if (closed.* or points.items.len == 0 or joins.items.len != points.items.len)
                return self.fail(expression_.span, "cycle is only valid as the closing endpoint of a path literal", .{});
            closed.* = true;
        },
        else => try points.append(self.build.syntax_allocator, expression_),
    }
}

pub fn namedConstant(name: []const u8) ?Value {
    if (units.unitNamed(name)) |unit| return .{ .quantity = units.applyUnit(1, unit) catch unreachable };
    return null;
}

fn zeroLiteral(expression: *ast.Expr) bool {
    return switch (expression.value) {
        .grouped => |inner| zeroLiteral(inner),
        .integer => |value| value == 0,
        .float => |value| value == 0,
        .unary => |unary| unary.op != .logical_not and zeroLiteral(unary.operand),
        else => false,
    };
}
