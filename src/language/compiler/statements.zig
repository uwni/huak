//! Statements: the dispatcher, assignments, mutations through members, indexes and list appends, and top-level declarations.
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Span = source.Span;
const typst = @import("typst.zig");
const expressions = @import("expressions.zig");
const blocks = @import("blocks.zig");
const modules = @import("modules.zig");
const control = @import("control.zig");
const symbols = @import("symbols.zig");
const evaluation = @import("evaluation.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const ungroup = ast.ungroup;

pub fn compileStatements(self: *Compiler, context: *Context, statements_: []const *ast.Stmt) anyerror!void {
    context.block_depth += 1;
    defer context.block_depth -= 1;
    for (statements_) |statement| try compileStatement(self, context, statement);
}

pub fn isValueStatement(stmt: *const ast.Stmt) bool {
    if (stmt.value != .expression) return false;
    const expr = stmt.value.expression;
    if (expr.value == .conditional and expr.value.conditional.otherwise == null) return false;
    return true;
}

/// Compile a statement body in value context (used by `block`, `if` expression
/// branches, and `expand_block` templates/tail insertions).
pub fn compileBodyValue(self: *Compiler, context: *Context, body: []const *ast.Stmt, expected: ?bc.Type, span: Span) anyerror!Context.Ref {
    context.block_depth += 1;
    defer context.block_depth -= 1;
    if (definitelyExits(body)) {
        for (body) |stmt| try compileStatement(self, context, stmt);
        return (try context.constant(.unit, span)).as(.any);
    }
    if (body.len == 0) return context.constant(.unit, span);
    for (body[0 .. body.len - 1]) |stmt| try compileStatement(self, context, stmt);
    const last = body[body.len - 1];
    if (last.value == .insertion) return blocks.compileInsertion(self, context, expected, true, last.span);
    if (isValueStatement(last)) return expressions.compileExpressionWithExpected(self, context, last.value.expression, expected);
    try compileStatement(self, context, last);
    return context.constant(.unit, span);
}

fn setBindingType(self: *Compiler, context: *Context, binding: *symbols.Binding, name: []const u8, kind: bc.Type) void {
    binding.symbol.kind = kind;
    binding.symbol.inferable = false;
    if (binding.local) {
        const entry = context.locals.getPtr(binding.declaration).?;
        entry.kind = kind;
        entry.inferable = false;
        context.local_types.items[binding.symbol.index] = kind;
    } else if (!context.type_only or context.entry) {
        symbols.setGlobalType(self, name, kind);
    }
}

fn compileAssignment(self: *Compiler, context: *Context, name: []const u8, annotation: ?ast.Annotation, value: *ast.Expr, declaration: bool, span: Span) !void {
    var binding = try context.resolve(name, span) orelse return self.fail(span, "name '{s}' is not an assignable value", .{name});
    if (!declaration and binding.local and span.start < binding.symbol.available_after)
        return self.fail(span, "local variable assigned before its declaration", .{});
    if (binding.symbol.readonly) return self.fail(span, "cannot assign readonly parameter '{s}'", .{name});
    const initial_write = context.entry and !binding.local and !binding.symbol.header_visible and binding.symbol.inferable;
    // A fixed local type is already portable, except function signatures
    // interned in the scan's private table.
    const local_source = declaration and binding.local and (binding.symbol.inferable or binding.symbol.kind.unwrap().functionIndex() != null);
    const track = self.forward == .scanning and context.entry and
        (initial_write or local_source or (!declaration and binding.mayNarrow(self)));
    var capture: @import("Forward.zig").Capture = .{ .parent = context.capture, .position = span.start };
    if (track) context.capture = &capture;
    defer context.capture = capture.parent;
    if (binding.symbol.inferable) {
        if (binding.local and declaration and annotation != null) {
            setBindingType(self, context, &binding, name, try self.typeOfInContext(context, annotation.?));
        } else if (!binding.local and declaration and annotation != null) {
            _ = try symbols.resolveGlobal(self, context, binding.symbol.index, span);
            binding.symbol = self.environment.globals.get(name).?;
        }
    }
    const expected: ?bc.Type = if (binding.symbol.inferable) null else binding.symbol.kind;
    // A module assigned to a name is named after it, like a file.
    const actual = if (value.value == .typst_module)
        try typst.compileTypstModule(self, context, value.value.typst_module, value.span, name)
    else
        try expressions.compileExpressionWithExpected(self, context, value, expected);
    // The first script write establishes an unannotated global's type.
    // Function bodies and defaults never define their module's bindings.
    if ((declaration or initial_write) and annotation == null and binding.symbol.inferable) {
        setBindingType(self, context, &binding, name, actual.kind);
    } else try self.require(binding.symbol.kind, actual.kind, value.span);
    try context.store(binding, actual, span);
    const proof = if (track)
        try self.forward.scanning.remember(capture, binding, value, annotation, span.end, declaration or initial_write, actual.kind)
    else
        null;
    try context.type_env.onAssign(self, binding, actual.kind, declaration, proof);
}

fn compileStatement(self: *Compiler, context: *Context, statement_: *ast.Stmt) anyerror!void {
    const span = statement_.span;
    switch (statement_.value) {
        .expression => |expression| {
            if (expression.value == .conditional) {
                try control.compileConditional(self, context, expression.value.conditional, null, .statement, span);
            } else {
                const discarded = try expressions.compileExpression(self, context, expression);
                _ = try context.effect(.{ .op = .pop }, discarded.window(), span);
            }
        },
        .expand_block, .default_output, .exported, .parameter, .function, .structure, .precedence_group => try compileDeclaration(self, context, statement_),
        .insertion => try blocks.compileInsertion(self, context, null, false, span),
        .assignment => |assignment| try compileAssignment(self, context, assignment.name, assignment.annotation, assignment.value, assignment.declaration, span),
        .set, .list_append, .append_to => try compileMutation(self, context, statement_),
        .imported => |imp| {
            if (modules.importInitializer(self, span)) |module| _ = try context.effect(.{ .op = .import_module, .a = module }, context.window(), span);
            if (imp.exported) {
                if (!context.entry or context.block_depth != 1) return self.fail(span, "export declarations must be at script top level", .{});
                switch (imp.form) {
                    .namespace => |alias| try modules.exportNameAt(self, alias, span, span, span.end, null),
                    .selected => |bindings| for (bindings) |binding| try modules.exportNameAt(self, binding.alias, span, binding.span, binding.span.end, null),
                    .all => if (self.environment.unit.importTargetAt(span.start)) |target| {
                        for (self.build.graph.units.items[target].public_names.keys()) |key| {
                            try modules.exportNameAt(self, key, span, span, span.end, null);
                        }
                    },
                }
            }
        },
        .mixfix_binding => |binding| {
            if (binding.target.namespace == null) if (try context.resolve(binding.target.name, span)) |value| {
                try self.require(.function, value.symbol.kind, span);
                if (value.local and span.start < value.symbol.available_after)
                    return self.fail(span, "mixfix function used before its declaration is complete", .{});
            };
        },
        // A show path is lexical metadata, not an evaluated statement. It
        // is checked here, where template bodies still see the expansion's
        // locals, and loaded again by each typ block in its scope.
        .typst_show => |path| _ = try typst.typstShowBase(self, context, path, span),
        .return_value, .break_loop, .continue_loop, .while_loop, .for_loop => try control.compileControl(self, context, statement_),
    }
}

/// Assignments through a member or an index, and list appends.
fn compileMutation(self: *Compiler, context: *Context, statement_: *ast.Stmt) anyerror!void {
    const span = statement_.span;
    switch (statement_.value) {
        .set => |assignment| {
            const target = ungroup(assignment.target);
            switch (target.value) {
                .member => |member| {
                    const object = try expressions.compileExpression(self, context, member.object);
                    const field = try self.recordField(object.kind, member.name, target.span);
                    if (field == null and !object.kind.is(.any)) return self.fail(target.span, "type {f} has no writable field '{s}'", .{ self.fmtType(object.kind), member.name });
                    const actual = try expressions.compileExpressionWithExpected(self, context, assignment.value, if (field) |f| f.kind else null);
                    if (field) |f| try self.require(f.kind, actual.kind, assignment.value.span);
                    const name = if (field) |f| f.name else member.name;
                    const index = try context.addConstant(.{ .string = name }, target.span);
                    _ = try context.effect(.{ .op = .set_field, .a = index, .b = if (field) |f| f.slot else 0 }, .of(&.{ object, actual }), span);
                },
                .index => |index| {
                    const object = try expressions.compileExpression(self, context, index.object);
                    const key_type = @import("../TypeContract.zig").keyType(object.kind);
                    if (key_type == null and !object.kind.is(.any)) return self.fail(target.span, "indexed assignment requires a list or dictionary", .{});
                    const key = try expressions.compileExpression(self, context, index.index);
                    if (key_type) |expected_key| try self.require(expected_key, key.kind, index.index.span);
                    const actual = try expressions.compileExpression(self, context, assignment.value);
                    _ = try context.effect(.{ .op = .set_index }, .of(&.{ object, key, actual }), span);
                },
                else => return self.fail(target.span, "invalid assignment target", .{}),
            }
        },
        .list_append => |append| {
            const binding = try context.resolve(append.name, span) orelse return self.fail(span, "unknown list variable '{s}'", .{append.name});
            if (binding.symbol.readonly and binding.module == null) return self.fail(span, "cannot modify readonly parameter '{s}'", .{append.name});
            const list = try context.load(binding, span);
            try self.require(bc.Op.list_append.fixedInput(0), list.kind, span);
            const value = try expressions.compileExpression(self, context, append.value);
            _ = try context.effect(.{ .op = .list_append }, .of(&.{ list, value }), span);
        },
        .append_to => |append| {
            const list = try expressions.compileExpression(self, context, append.target);
            try self.require(bc.Op.list_append.fixedInput(0), list.kind, append.target.span);
            const value = try expressions.compileExpression(self, context, append.value);
            _ = try context.effect(.{ .op = .list_append }, .of(&.{ list, value }), span);
        },
        else => unreachable,
    }
}

/// Declarations allowed only at script top level, and the default output.
fn compileDeclaration(self: *Compiler, context: *Context, statement_: *ast.Stmt) anyerror!void {
    const span = statement_.span;
    switch (statement_.value) {
        .expand_block => |definition| {
            if (!context.entry or context.block_depth != 1) return self.fail(span, "expand_block declarations must be at script top level", .{});
            var check = struct {
                found: ?Span = null,
                pub fn enter(visitor: *@This(), node: ast_walk.Node) !bool {
                    if (visitor.found != null) return false;
                    if (node == .statement) switch (node.statement.value) {
                        .return_value => {
                            visitor.found = node.statement.span;
                            return false;
                        },
                        .function, .expand_block => return false,
                        else => {},
                    };
                    return true;
                }
            }{};
            try ast_walk.walkStatements(&check, definition.body);
            if (check.found) |ret_span| return self.fail(ret_span, "return is not allowed in an expand_block definition; use a tail expression instead", .{});
            if (definition.exported) try modules.exportName(self, definition.name, span, span, .block);
        },
        .default_output => |value| {
            if (!context.entry or context.block_depth != 1) return self.fail(span, "default output must be at script top level", .{});
            if (self.default_output != null) return self.fail(span, "duplicate default output", .{});
            const picture = try expressions.compileExpression(self, context, value);
            try self.require(.picture, picture.kind, value.span);
            try symbols.declareGlobal(self, "<default>", .picture, false, false, span);
            const slot = self.environment.globals.get("<default>").?.index;
            self.default_output = .{ .name = bc.Output.default_name, .global = slot, .span = span };
            _ = try context.effect(.{ .op = .store_global, .a = slot }, picture.window(), span);
        },
        .exported => |exported| {
            if (!context.entry or context.block_depth != 1) return self.fail(span, "export declarations must be at script top level", .{});
            if (exported.value) |value| try compileAssignment(self, context, exported.names[0].name, exported.annotation, value, true, span);
            for (exported.names) |name| try modules.exportName(self, name.name, span, name.span, null);
        },
        .parameter => |parameter| {
            if (context.type_only) return;
            if (!context.entry or context.block_depth != 1) return self.fail(span, "param declarations must be at script top level", .{});
            const binding = &self.parameters.items[self.next_parameter];
            self.next_parameter += 1;
            if (!binding.kind.isCliParameter()) return self.fail(if (parameter.annotation) |annotation| annotation.span else span, "command-line parameters support int, float, bool, string, length, and angle", .{});
            if (parameter.annotation != null) {
                if (parameter.default) |expr| binding.default = try evaluation.constantValue(self, self.allocator, expr, null);
            }
            if (binding.default) |value| try self.require(binding.kind, value.valueType(), parameter.default.?.span);
            if (self.environment.module_index != 0 and binding.default == null) return self.fail(span, "imported module parameter '{s}' requires a default", .{parameter.name});
        },
        .function => |function| {
            if (!context.entry or context.block_depth != 1) return self.fail(span, "functions must be declared at script top level", .{});
            if (function.exported) try modules.exportName(self, function.name, span, span, .function);
        },
        .structure => |structure| {
            if (!context.entry or context.block_depth != 1) return self.fail(span, "struct declarations must be at script top level", .{});
            if (structure.exported) try modules.exportName(self, structure.name, span, span, .record);
        },
        .precedence_group => |group| {
            if (!context.entry or context.block_depth != 1) return self.fail(span, "precedence declarations must be at script top level", .{});
            if (group.exported) try modules.exportName(self, group.name, span, span, null);
        },
        else => unreachable,
    }
}

pub fn definitelyReturns(statements: []const *ast.Stmt) bool {
    return definitelyLeaves(statements, false);
}

pub fn definitelyExits(statements: []const *ast.Stmt) bool {
    return definitelyLeaves(statements, true);
}

fn definitelyLeaves(statements: []const *ast.Stmt, include_loop_exits: bool) bool {
    for (statements) |statement| switch (statement.value) {
        .return_value => return true,
        .break_loop, .continue_loop => if (include_loop_exits) return true,
        .expression => |expr| if (exprDefinitelyLeaves(expr, include_loop_exits)) return true,
        .assignment => |assignment| if (exprDefinitelyLeaves(assignment.value, include_loop_exits)) return true,
        else => {},
    };
    return false;
}

pub fn templateReachesInsertion(body: []const *ast.Stmt) bool {
    for (body) |stmt| switch (stmt.value) {
        .insertion => return true,
        .expression => |expr| {
            const inner = ungroup(expr);
            if (inner.value == .block and templateReachesInsertion(inner.value.block)) return true;
        },
        else => {},
    };
    return false;
}

fn exprDefinitelyLeaves(expr_: *const ast.Expr, include_loop_exits: bool) bool {
    const expr = ungroup(expr_);
    return switch (expr.value) {
        .block => |body| definitelyLeaves(body, include_loop_exits),
        .conditional => |conditional| blk: {
            if (conditional.branches.len != 0 and exprDefinitelyLeaves(conditional.branches[0].condition, include_loop_exits)) break :blk true;
            const otherwise = conditional.otherwise orelse break :blk false;
            if (!definitelyLeaves(otherwise, include_loop_exits)) break :blk false;
            for (conditional.branches) |branch| if (!definitelyLeaves(branch.body, include_loop_exits)) break :blk false;
            break :blk true;
        },
        .expansion => |invocation| blk: {
            for (invocation.args) |arg| if (exprDefinitelyLeaves(arg, include_loop_exits)) break :blk true;
            break :blk templateReachesInsertion(invocation.definition.value.expand_block.body) and
                definitelyLeaves(invocation.body, include_loop_exits);
        },
        .unary => |u| exprDefinitelyLeaves(u.operand, include_loop_exits),
        .binary => |b| blk: {
            if (exprDefinitelyLeaves(b.left, include_loop_exits)) break :blk true;
            if (b.op == .logical_and or b.op == .logical_or or b.op == .coalesce) break :blk false;
            break :blk exprDefinitelyLeaves(b.right, include_loop_exits);
        },
        .call => |c| blk: {
            for (c.args) |arg| if (exprDefinitelyLeaves(arg, include_loop_exits)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}
