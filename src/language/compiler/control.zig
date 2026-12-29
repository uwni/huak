//! Branches, loops, list comprehensions, and return, break and continue.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Span = source.Span;
const expressions = @import("expressions.zig");
const statements = @import("statements.zig");
const specialize = @import("specialize.zig");
const function_types = @import("../function_types.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const TypeEnv = @import("TypeEnv.zig");
const symbols = @import("symbols.zig");
const Binding = symbols.Binding;
const condition_type = bc.Op.jump_if_false.fixedInput(0);

pub const Loop = struct {
    breaks: std.ArrayList(u32) = .empty,
    break_facts: TypeEnv.Map = .{},
    continues: std.ArrayList(u32) = .empty,
    first_discarded: u32,
    first_write: u32,
};

pub fn compileControl(self: *Compiler, context: *Context, statement_: *ast.Stmt) anyerror!void {
    const span = statement_.span;
    switch (statement_.value) {
        .return_value => |value| {
            if (!context.allow_return) return self.fail(span, "return is only valid inside a function", .{});
            const entry = context.next_slot;
            defer context.next_slot = entry;
            // A return inside a discarded block still supplies the function result.
            if (context.result_inference) |inference| {
                self.dependency = inference;
                context.demand = .value;
            }
            const expected: ?Type = if (context.result_inference != null) null else context.result;
            var actual = if (value) |expression|
                try expressions.compileExpressionWithExpected(self, context, expression, expected)
            else
                try context.constant(.unit, span);
            if (context.result_inference != null) {
                context.inferred_result = specialize.joinResult(self.build.function_types.items, context.inferred_result, actual.kind);
            } else {
                try self.requireValue(context.result, actual, span);
            }
            if (entry > 0) {
                const kind = expected orelse actual.kind;
                const slot = try context.temporary(kind, span);
                _ = try context.effect(.{ .op = .store_local, .a = slot }, actual.window(), span);
                try context.discardAfter(0, span);
                actual = try context.read(.local, slot, kind, span);
            }
            _ = try context.effect(.{ .op = .return_value }, actual.window(), span);
        },
        .break_loop, .continue_loop => {
            const word = if (statement_.value == .break_loop) "break" else "continue";
            if (context.comprehension_loop_base) |base| if (context.loops.items.len <= base)
                return self.fail(span, "{s} is not allowed inside a list comprehension", .{word});
            if (context.loops.items.len == 0) return self.fail(span, "{s} is only valid inside a loop", .{word});
            const loop = context.loops.items[context.loops.items.len - 1];
            if (context.uses) |uses| uses.escape(loop.first_write);

            // Expressions may contain blocks. Discard their unfinished
            // operands before transferring control out of the expression.
            const entry = context.next_slot;
            defer context.next_slot = entry;
            try context.discardAfter(loop.first_discarded, span);
            const instruction = try context.effect(.{ .op = .jump }, context.window(), span);
            const memory = context.localAllocator();
            if (statement_.value == .break_loop) {
                if (loop.breaks.items.len == 0) {
                    loop.break_facts = try context.type_env.snapshot(memory);
                } else try TypeEnv.retain(memory, &loop.break_facts, context.type_env.narrowed);
                try loop.breaks.append(memory, instruction);
            } else try loop.continues.append(memory, instruction);
        },
        .while_loop => |while_loop| {
            const alloc = context.localAllocator();
            try context.type_env.invalidateRepeated(context, .{ .loop = .{ .condition = while_loop.condition, .body = while_loop.body } });
            const loop = try newLoop(context);
            const head = context.code.len;
            const condition = try expressions.compileForEffects(self, context, while_loop.condition);
            try self.require(condition_type, condition.kind, while_loop.condition.span);
            const exit = try context.effect(.{ .op = .jump_if_false }, condition.window(), span);
            const after_cond = try context.type_env.snapshot(alloc);
            try context.type_env.apply(alloc, condition.facts, true);
            try statements.compileStatements(self, context, while_loop.body);
            _ = try context.effect(.{ .op = .jump, .a = try self.narrow(head, span) }, context.window(), span);
            try context.patch(exit, context.code.len);
            try context.type_env.restore(alloc, after_cond);
            try context.type_env.apply(alloc, condition.facts, false);
            try finishLoop(context, loop, head);
        },
        .for_loop => |for_loop| try forLoop(self, context, for_loop, span),
        else => unreachable,
    }
}

pub fn compileConditional(
    self: *Compiler,
    context: *Context,
    conditional: ast.Conditional,
    expected: ?Type,
    comptime mode: enum { statement, value },
    span: Span,
) anyerror!(if (mode == .value) Context.Ref else void) {
    if (mode == .value and conditional.otherwise == null)
        return self.fail(span, "if expression requires an else branch", .{});
    const alloc = context.localAllocator();
    const entry = context.next_slot;
    var exits: std.ArrayList(u32) = .empty;
    var surviving: ?TypeEnv.Map = null;
    var result: ?Context.Ref = null;
    for (conditional.branches) |branch| {
        context.next_slot = entry;
        const test_value = try expressions.compileForEffects(self, context, branch.condition);
        try self.require(condition_type, test_value.kind, branch.condition.span);
        const skip = try context.effect(.{ .op = .jump_if_false }, test_value.window(), branch.condition.span);
        // Preserve any global narrowings cleared during condition evaluation.
        const after_cond = try context.type_env.snapshot(alloc);
        try context.type_env.apply(alloc, test_value.facts, true);
        if (mode == .statement or statements.definitelyExits(branch.body)) {
            try statements.compileStatements(self, context, branch.body);
            if (!statements.definitelyExits(branch.body)) {
                try context.type_env.join(alloc, &surviving);
                try exits.append(alloc, try context.effect(.{ .op = .jump }, context.window(), span));
            }
        } else {
            const value = try statements.compileBodyValue(self, context, branch.body, expected, span);
            result = joinBranches(self, result, value, expected);
            try context.type_env.join(alloc, &surviving);
            try exits.append(alloc, try context.effect(.{ .op = .jump }, context.window(), span));
        }
        try context.patch(skip, context.code.len);
        try context.type_env.restore(alloc, after_cond);
        try context.type_env.apply(alloc, test_value.facts, false);
    }
    context.next_slot = entry;
    if (conditional.otherwise) |otherwise| {
        if (mode == .statement or statements.definitelyExits(otherwise)) {
            try statements.compileStatements(self, context, otherwise);
            if (!statements.definitelyExits(otherwise)) {
                try context.type_env.join(alloc, &surviving);
            }
        } else {
            const value = try statements.compileBodyValue(self, context, otherwise, expected, span);
            result = joinBranches(self, result, value, expected);
            try context.type_env.join(alloc, &surviving);
        }
    } else {
        try context.type_env.join(alloc, &surviving);
    }
    for (exits.items) |exit| try context.patch(exit, context.code.len);
    try context.type_env.restore(alloc, surviving orelse .{});
    if (mode == .statement) return;
    if (result) |value| {
        context.next_slot = value.slot + 1;
        return value;
    }
    return (try context.constant(.unit, span)).as(.any);
}

fn joinBranches(self: *Compiler, previous: ?Context.Ref, value: Context.Ref, expected: ?Type) Context.Ref {
    const prior = previous orelse return value;
    return prior.join(value, function_types.joinType(self.build.function_types.items, prior.kind, value.kind, expected));
}

fn newLoop(context: *Context) !*Loop {
    const loop = try context.localAllocator().create(Loop);
    loop.* = .{ .first_discarded = context.next_slot, .first_write = @import("ValueUses.zig").boundary(context) };
    try context.loops.append(context.localAllocator(), loop);
    return loop;
}

fn finishLoop(context: *Context, loop: *Loop, continue_target: usize) !void {
    if (loop.breaks.items.len != 0)
        try TypeEnv.retain(context.localAllocator(), &context.type_env.narrowed, loop.break_facts);
    try context.type_env.recycle(context.localAllocator(), loop.break_facts);
    for (loop.breaks.items) |instruction| try context.patch(instruction, context.code.len);
    for (loop.continues.items) |instruction| try context.patch(instruction, continue_target);
    _ = context.loops.pop();
}

pub const IterationInput = struct {
    iterable: ast.Iterable,
    span: Span,

    fn specifiesUnit(kind: Type) bool {
        const dimension = kind.scalarDimension() orelse return false;
        return !dimension.eql(.scalar);
    }

    /// A range variable inherits its type from all three bounds. The
    /// projection consumes the same checked inputs as iterate_init.
    pub fn compile(input: IterationInput, context: *Context) anyerror!struct { init: bc.Instruction, inputs: Context.Window, kind: Type, real: bool } {
        const self = context.compiler;
        const iterable = input.iterable;
        const span = input.span;
        const mode: bc.Instruction.IterationSource = switch (iterable) {
            .range => .range,
            .collection => .list,
        };
        const init: bc.Instruction = .{ .op = .iterate_init, .a = @backingInt(mode) };
        var inputs = context.window();
        var real = false;
        const kind: Type = switch (iterable) {
            .range => |range| range_type: {
                const first = try expressions.compileExpression(self, context, range.start);
                try self.requireValue(inputs.nextKind(init), first, range.start.span);
                inputs.append(first);
                const stop = try expressions.compileExpression(self, context, range.stop.?);
                try self.requireValue(inputs.nextKind(init), stop, range.stop.?.span);
                inputs.append(stop);
                const step = if (range.step) |expression|
                    try expressions.compileExpression(self, context, expression)
                else
                    try context.constant(.{ .int = 1 }, span);
                try self.requireValue(inputs.nextKind(init), step, span);
                inputs.append(step);
                // Fixed bounds keep their strict checks, even for zero. A
                // unit on the step alone fixes the axis only when the start
                // has a known dimension. The implicit step is always one.
                const fixed = specifiesUnit(first.kind) or specifiesUnit(stop.kind) or
                    (first.kind.scalarDimension() != null and specifiesUnit(step.kind));
                var bound: Type = .any;
                const values = [_]?*ast.Expr{ range.start, range.stop, range.step };
                for ([_]Type{ first.observed(), stop.observed(), step.observed() }, values) |part, expr| {
                    if (fixed and part.scalarDimension() == null) continue;
                    bound = @import("inference.zig").mergeCoordinate(bound, part, if (fixed) null else expr) orelse
                        return self.incompatibleDimensions(span, bound, part);
                }
                const isReal = @import("inference.zig").isReal;
                real = isReal(context, first) or isReal(context, stop) or isReal(context, step);
                break :range_type first.kind.join(stop.kind).join(step.kind);
            },
            .collection => |expression| collection_type: {
                const collection = try expressions.compileForEffects(self, context, expression);
                if (!inputs.nextKind(init).accepts(collection.kind))
                    return self.fail(expression.span, "for requires a list or numeric range, found {f}", .{self.fmtType(collection.kind)});
                inputs.append(collection);
                break :collection_type .any;
            },
        };
        return .{ .init = init, .inputs = inputs, .kind = kind, .real = real };
    }
};

const IterationState = struct {
    current_slot: u32,
    head: usize,
    empty: Context.Ref,

    fn begin(self: *Compiler, context: *Context, name_span: Span, iterable: ast.Iterable, span: Span) anyerror!IterationState {
        const binding: Binding = .{ .symbol = context.locals.get(name_span.start).?, .local = true, .declaration = name_span.start };
        const demand = context.demand;
        const input: IterationInput = .{ .iterable = iterable, .span = span };
        context.demand = try context.writeDemand(.{ .iteration = &input });
        defer context.demand = demand;
        var inference: symbols.Inference = .{};
        const infer = context.infersBindings() and !context.type_only and iterable == .range;
        if (infer) inference.begin(self);
        defer if (infer) inference.end(self, .independent);
        const result = try input.compile(context);
        const kind = result.kind;
        // Iteration state belongs to this activation's locals, not the user
        // variable. Rebinding that variable never changes the next element.
        // A numeric join can still produce an integer. Store normalized
        // values without coercion, including the initial loop binding.
        const storage: Type = if (kind.is(.number) and !result.real) .scalar else kind;
        const current_slot = try context.temporary(storage, span);
        for (1..bc.Instruction.Iteration.slots) |_| _ = try context.temporary(storage, span);
        const state = try context.emit(result.init, result.inputs, span);
        context.locals.getPtr(binding.declaration).?.kind = kind;
        context.locals.getPtr(binding.declaration).?.inferable = false;
        context.local_types.items[binding.symbol.index] = storage;
        const first = try context.emit(.{ .op = .iterate_test, .b = current_slot }, state.values, span);
        const head = context.code.len;
        try context.store(binding, first.at(0, kind), span);
        try context.establish(context.demand, binding, kind);
        if (infer) try inference.constrain(context, binding);
        return .{ .current_slot = current_slot, .head = head, .empty = first.at(0, .unit) };
    }

    fn emitAdvanceAndExit(self: IterationState, compiler: *Compiler, context: *Context, span: Span) !usize {
        const advance = context.code.len;
        const next = try context.define(.{ .op = .iterate_advance, .a = try compiler.narrow(self.head, span), .b = self.current_slot }, context.window(), .unit, span);
        // Both iterator exits leave a value that must be discarded.
        if (self.empty.origin) |site| try context.patch(site.register, context.code.len);
        const exhausted = self.empty.join(next, .unit);
        _ = try context.effect(.{ .op = .pop }, exhausted.window(), span);
        return advance;
    }
};

fn forLoop(self: *Compiler, context: *Context, loop_: @FieldType(@FieldType(ast.Stmt, "value"), "for_loop"), span: Span) anyerror!void {
    const state = try IterationState.begin(self, context, loop_.name_span, loop_.iterable, span);
    // Drop body-mutated narrowings after evaluating the iterable so calls in
    // the iterable already invalidated globals before snapshotting `before_body`.
    try context.type_env.invalidateRepeated(context, .{ .loop = .{ .body = loop_.body } });
    const before_body = try context.type_env.snapshot(context.localAllocator());
    const loop = try newLoop(context);
    try statements.compileStatements(self, context, loop_.body);
    const advance = try state.emitAdvanceAndExit(self, context, span);
    try context.type_env.restore(context.localAllocator(), before_body);
    try finishLoop(context, loop, advance);
}

const Comprehension = @FieldType(@FieldType(ast.Expr, "value"), "comprehension");

pub fn compileComprehension(self: *Compiler, context: *Context, comp: Comprehension, span: Span) anyerror!Context.Ref {
    const result_slot = try context.temporary(.list, span);
    const list = try context.fixed(.{ .op = .make_list }, context.window(), span);
    _ = try context.effect(.{ .op = .store_local, .a = result_slot }, list.window(), span);

    const saved_base = context.comprehension_loop_base;
    context.comprehension_loop_base = context.loops.items.len;
    defer context.comprehension_loop_base = saved_base;

    try compileComprehensionClauses(self, context, result_slot, comp, 0, 0, span);
    return context.read(.local, result_slot, list.kind, span);
}

fn compileComprehensionClauses(
    self: *Compiler,
    context: *Context,
    result_slot: u32,
    comp: Comprehension,
    index: usize,
    cursor: u32,
    span: Span,
) anyerror!void {
    const clauses = comp.clauses[index..];
    const element = comp.element;
    if (clauses.len == 0) {
        const list = try context.read(.local, result_slot, .list, element.span);
        const value = try expressions.compileExpression(self, context, element);
        // Only a single unfiltered iterator has one result per item.
        const hint = if (comp.clauses.len == 1) cursor + 1 else 0;
        _ = try context.effect(.{ .op = .list_collect, .a = hint }, .of(&.{ list, value }), element.span);
        return;
    }
    const alloc = context.localAllocator();
    switch (clauses[0]) {
        .for_clause => |clause| {
            const state = try IterationState.begin(self, context, clause.name_span, clause.iterable, span);
            try context.type_env.invalidateRepeated(context, .{ .comprehension = .{ .clauses = clauses[1..], .element = element } });
            const before_body = try context.type_env.snapshot(alloc);
            try compileComprehensionClauses(self, context, result_slot, comp, index + 1, state.current_slot, span);
            _ = try state.emitAdvanceAndExit(self, context, span);
            try context.type_env.restore(alloc, before_body);
        },
        .if_clause => |condition| {
            const test_value = try expressions.compileForEffects(self, context, condition);
            try self.require(condition_type, test_value.kind, condition.span);
            const skip = try context.effect(.{ .op = .jump_if_false }, test_value.window(), condition.span);
            const after_cond = try context.type_env.snapshot(alloc);
            try context.type_env.apply(alloc, test_value.facts, true);
            try compileComprehensionClauses(self, context, result_slot, comp, index + 1, cursor, span);
            try context.patch(skip, context.code.len);
            try context.type_env.restore(alloc, after_cond);
        },
    }
}
