//! Branches, loops, list comprehensions, and return, break and continue.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Span = source.Span;
const expressions = @import("expressions.zig");
const statements = @import("statements.zig");
const operators = @import("operators.zig");
const specialize = @import("specialize.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const TypeEnv = @import("TypeEnv.zig");
const symbols = @import("symbols.zig");
const Binding = symbols.Binding;

pub const Loop = struct {
    breaks: std.ArrayList(u32) = .empty,
    continues: std.ArrayList(u32) = .empty,
    stack_depth: usize,
};

pub fn compileControl(self: *Compiler, context: *Context, statement_: *ast.Stmt) anyerror!void {
    const span = statement_.span;
    switch (statement_.value) {
        .return_value => |value| {
            if (!context.allow_return) return self.fail(span, "return is only valid inside a function", .{});
            const entry_depth = context.stack_depth;
            defer context.stack_depth = entry_depth;
            const expected: ?Type = if (context.infer_result) null else context.result;
            const actual = if (value) |expression| try expressions.compileExpressionWithExpected(self, context, expression, expected) else blk: {
                try context.constant(.unit, span);
                break :blk Type.unit;
            };
            if (context.infer_result) {
                context.inferred_result = specialize.joinResult(context.inferred_result, actual);
            } else {
                try self.require(context.result, actual, span);
            }
            if (entry_depth > 0) {
                const slot = try context.temporary(if (context.infer_result) actual else context.result, span);
                _ = try context.emit(.store_local, slot, 0, span);
                while (context.stack_depth > 0) _ = try context.emit(.pop, 0, 0, span);
                _ = try context.emit(.load_local, slot, 0, span);
            }
            _ = try context.emit(.return_value, 0, 0, span);
        },
        .break_loop, .continue_loop => {
            const word = if (statement_.value == .break_loop) "break" else "continue";
            if (context.comprehension_loop_base) |base| if (context.loops.items.len <= base)
                return self.fail(span, "{s} is not allowed inside a list comprehension", .{word});
            if (context.loops.items.len == 0) return self.fail(span, "{s} is only valid inside a loop", .{word});
            const loop = context.loops.items[context.loops.items.len - 1];

            // Expressions may contain blocks. Discard their unfinished
            // operands before transferring control out of the expression.
            const depth = context.stack_depth;
            defer context.stack_depth = depth;
            while (context.stack_depth > loop.stack_depth) _ = try context.emit(.pop, 0, 0, span);
            const instruction = try context.emit(.jump, 0, 0, span);
            if (statement_.value == .break_loop) try loop.breaks.append(self.allocator, instruction) else try loop.continues.append(self.allocator, instruction);
        },
        .while_loop => |while_loop| {
            const alloc = self.build.syntax_allocator;
            try context.type_env.invalidateLoop(context, while_loop.body);
            const loop = try newLoop(self, context);
            const head = context.code.len;
            try self.require(.boolean, try expressions.compileExpression(self, context, while_loop.condition), while_loop.condition.span);
            const cond_facts = try TypeEnv.extractFacts(self, context, while_loop.condition);
            const exit = try context.emit(.jump_if_false, 0, 0, span);
            const after_cond = try context.type_env.snapshot(alloc);
            try context.type_env.apply(alloc, cond_facts.when_true);
            try statements.compileStatements(self, context, while_loop.body);
            _ = try context.emit(.jump, try self.narrow(head, span), 0, span);
            try context.patch(exit, context.code.len);
            try finishLoop(self, context, loop, head);
            context.type_env.restore(after_cond);
            if (loop.breaks.items.len == 0) {
                try context.type_env.apply(alloc, cond_facts.when_false);
            } else {
                try context.type_env.invalidateLoop(context, while_loop.body);
            }
        },
        .for_loop => |for_loop| try forLoop(self, context, for_loop, span),
        else => unreachable,
    }
}

pub fn compileConditionalStmt(self: *Compiler, context: *Context, conditional: ast.Conditional, span: Span) anyerror!void {
    const alloc = self.build.syntax_allocator;
    var exits: std.ArrayList(u32) = .empty;
    var surviving: std.ArrayList(TypeEnv.Map) = .empty;
    var fallthrough = try context.type_env.snapshot(alloc);
    for (conditional.branches) |branch| {
        context.type_env.restore(try fallthrough.clone(alloc));
        try self.require(.boolean, try expressions.compileExpression(self, context, branch.condition), branch.condition.span);
        const cond_facts = try TypeEnv.extractFacts(self, context, branch.condition);
        const skip = try context.emit(.jump_if_false, 0, 0, branch.condition.span);
        // Preserve any global narrowings cleared during condition evaluation.
        const after_cond = try context.type_env.snapshot(alloc);
        try context.type_env.apply(alloc, cond_facts.when_true);
        try statements.compileStatements(self, context, branch.body);
        if (!statements.definitelyExits(branch.body)) {
            try surviving.append(alloc, try context.type_env.snapshot(alloc));
            try exits.append(alloc, try context.emit(.jump, 0, 0, span));
        }
        try context.patch(skip, context.code.len);
        context.type_env.restore(after_cond);
        try context.type_env.apply(alloc, cond_facts.when_false);
        fallthrough = try context.type_env.snapshot(alloc);
    }
    context.type_env.restore(fallthrough);
    if (conditional.otherwise) |otherwise| {
        try statements.compileStatements(self, context, otherwise);
        if (!statements.definitelyExits(otherwise)) {
            try surviving.append(alloc, try context.type_env.snapshot(alloc));
        }
    } else {
        try surviving.append(alloc, try context.type_env.snapshot(alloc));
    }
    for (exits.items) |exit| try context.patch(exit, context.code.len);
    context.type_env.restore(try TypeEnv.intersect(alloc, surviving.items));
}

pub fn compileConditionalExpr(self: *Compiler, context: *Context, conditional: ast.Conditional, span: Span) anyerror!Type {
    const otherwise = conditional.otherwise orelse return self.fail(span, "if expression requires an else branch", .{});
    const alloc = self.build.syntax_allocator;
    const entry_depth = context.stack_depth;
    var exits: std.ArrayList(u32) = .empty;
    var surviving: std.ArrayList(TypeEnv.Map) = .empty;
    var result_type: ?Type = null;
    var fallthrough = try context.type_env.snapshot(alloc);
    for (conditional.branches) |branch| {
        context.stack_depth = entry_depth;
        context.type_env.restore(try fallthrough.clone(alloc));
        try self.require(.boolean, try expressions.compileExpression(self, context, branch.condition), branch.condition.span);
        const cond_facts = try TypeEnv.extractFacts(self, context, branch.condition);
        const skip = try context.emit(.jump_if_false, 0, 0, branch.condition.span);
        const after_cond = try context.type_env.snapshot(alloc);
        try context.type_env.apply(alloc, cond_facts.when_true);
        if (statements.definitelyExits(branch.body)) {
            try statements.compileStatements(self, context, branch.body);
        } else {
            const branch_type = try statements.compileBodyValue(self, context, branch.body, span);
            result_type = if (result_type) |prev| Type.join(prev, branch_type) else branch_type;
            try surviving.append(alloc, try context.type_env.snapshot(alloc));
            try exits.append(alloc, try context.emit(.jump, 0, 0, span));
        }
        try context.patch(skip, context.code.len);
        context.type_env.restore(after_cond);
        try context.type_env.apply(alloc, cond_facts.when_false);
        fallthrough = try context.type_env.snapshot(alloc);
    }
    context.stack_depth = entry_depth;
    context.type_env.restore(fallthrough);
    if (statements.definitelyExits(otherwise)) {
        try statements.compileStatements(self, context, otherwise);
    } else {
        const else_type = try statements.compileBodyValue(self, context, otherwise, span);
        result_type = if (result_type) |prev| Type.join(prev, else_type) else else_type;
        try surviving.append(alloc, try context.type_env.snapshot(alloc));
    }
    for (exits.items) |exit| try context.patch(exit, context.code.len);
    context.type_env.restore(try TypeEnv.intersect(alloc, surviving.items));
    if (result_type) |kind| {
        context.stack_depth = entry_depth + 1;
        return kind;
    }
    context.stack_depth = entry_depth;
    try context.constant(.unit, span);
    return .any;
}

fn newLoop(self: *Compiler, context: *Context) !*Loop {
    const loop = try self.allocator.create(Loop);
    loop.* = .{ .stack_depth = context.stack_depth };
    try context.loops.append(self.allocator, loop);
    return loop;
}

fn finishLoop(_: *Compiler, context: *Context, loop: *Loop, continue_target: usize) !void {
    for (loop.breaks.items) |instruction| try context.patch(instruction, context.code.len);
    for (loop.continues.items) |instruction| try context.patch(instruction, continue_target);
    _ = context.loops.pop();
}

const IterationState = struct {
    binding: Binding,
    current_slot: u32,
    stop_slot: u32,
    step_slot: u32,

    fn begin(self: *Compiler, context: *Context, name_span: Span, iterable: ast.Iterable, span: Span) anyerror!IterationState {
        const binding: Binding = .{ .symbol = context.locals.get(name_span.start).?, .local = true, .declaration = name_span.start };
        const kind: Type = switch (iterable) {
            .range => |range| range_type: {
                const first = try expressions.compileExpression(self, context, range.start);
                try self.require(.scalar, first, range.start.span);
                const stop = try expressions.compileExpression(self, context, range.stop.?);
                try self.require(.scalar, stop, range.stop.?.span);
                const step = if (range.step) |expression| try expressions.compileExpression(self, context, expression) else step_type: {
                    try context.constant(.{ .int = 1 }, span);
                    break :step_type Type.int;
                };
                try self.require(.scalar, step, span);
                _ = try operators.binaryType(self, .less_equal, first, stop, span);
                _ = try operators.binaryType(self, .add, first, step, span);
                break :range_type if (first.is(.any) or stop.is(.any) or step.is(.any)) .any else if (first.is(.int) and stop.is(.int) and step.is(.int)) .int else if (first.eql(stop) and first.eql(step)) first else if (first.is(.int) or first.is(.number)) .number else .scalar;
            },
            .collection => |expression| collection_type: {
                const collection = try expressions.compileExpression(self, context, expression);
                if (!collection.is(.list) and !collection.is(.any))
                    return self.fail(expression.span, "for requires a list or numeric range, found {f}", .{self.fmtType(collection)});
                break :collection_type .any;
            },
        };
        // Iteration state belongs to this activation's locals, not the user
        // variable. Rebinding that variable never changes the next element.
        const state_kind: Type = if (iterable == .range) kind else .any;
        const current_slot = try context.temporary(state_kind, span);
        const stop_slot = try context.temporary(state_kind, span);
        const step_slot = try context.temporary(state_kind, span);
        _ = try context.emit(.iterate_init, @intFromBool(iterable == .collection), 0, span);
        _ = try context.emit(.store_local, step_slot, 0, span);
        _ = try context.emit(.store_local, stop_slot, 0, span);
        _ = try context.emit(.store_local, current_slot, 0, span);
        context.locals.getPtr(binding.declaration).?.kind = kind;
        context.locals.getPtr(binding.declaration).?.inferable = false;
        context.local_types.items[binding.symbol.index] = kind;
        return .{ .binding = binding, .current_slot = current_slot, .stop_slot = stop_slot, .step_slot = step_slot };
    }

    fn emitTest(self: IterationState, context: *Context, span: Span) !struct { head: usize, exit: u32 } {
        const head = context.code.len;
        _ = try context.emit(.load_local, self.current_slot, 0, span);
        _ = try context.emit(.load_local, self.stop_slot, 0, span);
        _ = try context.emit(.load_local, self.step_slot, 0, span);
        _ = try context.emit(.iterate_test, 0, 0, span);
        const exit = try context.emit(.jump_if_false, 0, 0, span);
        try context.store(self.binding, span);
        return .{ .head = head, .exit = exit };
    }

    fn emitAdvanceAndExit(self: IterationState, compiler: *Compiler, context: *Context, head: usize, exit: u32, entry_depth: usize, span: Span) !usize {
        const advance = context.code.len;
        _ = try context.emit(.load_local, self.current_slot, 0, span);
        _ = try context.emit(.load_local, self.stop_slot, 0, span);
        _ = try context.emit(.load_local, self.step_slot, 0, span);
        _ = try context.emit(.iterate_advance, 0, 0, span);
        const at_end = try context.emit(.jump_if_false, 0, 0, span);
        _ = try context.emit(.store_local, self.current_slot, 0, span);
        _ = try context.emit(.jump, try compiler.narrow(head, span), 0, span);
        // Both iterator exits leave a value that must be discarded.
        try context.patch(at_end, context.code.len);
        try context.patch(exit, context.code.len);
        context.stack_depth = entry_depth + 1;
        _ = try context.emit(.pop, 0, 0, span);
        return advance;
    }
};

fn forLoop(self: *Compiler, context: *Context, loop_: @FieldType(@FieldType(ast.Stmt, "value"), "for_loop"), span: Span) anyerror!void {
    const state = try IterationState.begin(self, context, loop_.name_span, loop_.iterable, span);
    // Drop body-mutated narrowings after evaluating the iterable so calls in
    // the iterable already invalidated globals before snapshotting `before_body`.
    try context.type_env.invalidateLoop(context, loop_.body);
    const before_body = try context.type_env.snapshot(self.build.syntax_allocator);
    const loop = try newLoop(self, context);
    const test_step = try state.emitTest(context, span);
    try statements.compileStatements(self, context, loop_.body);
    const advance = try state.emitAdvanceAndExit(self, context, test_step.head, test_step.exit, loop.stack_depth, span);
    try finishLoop(self, context, loop, advance);
    context.type_env.restore(before_body);
}

pub fn compileComprehension(self: *Compiler, context: *Context, comp: @FieldType(@FieldType(ast.Expr, "value"), "comprehension"), span: Span) anyerror!Type {
    const result_slot = try context.temporary(.list, span);
    _ = try context.emit(.make_list, 0, 0, span);
    _ = try context.emit(.store_local, result_slot, 0, span);

    const saved_base = context.comprehension_loop_base;
    context.comprehension_loop_base = context.loops.items.len;
    defer context.comprehension_loop_base = saved_base;

    try compileComprehensionClauses(self, context, result_slot, comp.element, comp.clauses, span);
    _ = try context.emit(.load_local, result_slot, 0, span);
    return .list;
}

fn compileComprehensionClauses(
    self: *Compiler,
    context: *Context,
    result_slot: u32,
    element: *ast.Expr,
    clauses: []const ast.ComprehensionClause,
    span: Span,
) anyerror!void {
    if (clauses.len == 0) {
        _ = try context.emit(.load_local, result_slot, 0, element.span);
        _ = try expressions.compileExpression(self, context, element);
        _ = try context.emit(.list_append_items, 1, try self.narrow(element.span.start, element.span), element.span);
        return;
    }
    const alloc = self.build.syntax_allocator;
    switch (clauses[0]) {
        .for_clause => |clause| {
            const state = try IterationState.begin(self, context, clause.name_span, clause.iterable, span);
            try context.type_env.invalidateComprehensionBody(context, clauses[1..], element);
            const before_body = try context.type_env.snapshot(alloc);
            const entry_depth = context.stack_depth;
            const test_step = try state.emitTest(context, span);
            try compileComprehensionClauses(self, context, result_slot, element, clauses[1..], span);
            _ = try state.emitAdvanceAndExit(self, context, test_step.head, test_step.exit, entry_depth, span);
            context.type_env.restore(before_body);
        },
        .if_clause => |condition| {
            try self.require(.boolean, try expressions.compileExpression(self, context, condition), condition.span);
            const cond_facts = try TypeEnv.extractFacts(self, context, condition);
            const skip = try context.emit(.jump_if_false, 0, 0, condition.span);
            const after_cond = try context.type_env.snapshot(alloc);
            try context.type_env.apply(alloc, cond_facts.when_true);
            try compileComprehensionClauses(self, context, result_slot, element, clauses[1..], span);
            try context.patch(skip, context.code.len);
            context.type_env.restore(after_cond);
        },
    }
}
