//! `expand_block` templates and their `...` insertion.
const std = @import("std");
const ast = @import("../ast.zig");
const Parser = @import("../Parser.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Value = bc.Value;
const Span = source.Span;
const ModuleGraph = @import("../ModuleGraph.zig");
const statements = @import("statements.zig");
const evaluation = @import("evaluation.zig");
const calls = @import("calls.zig");
const symbols = @import("symbols.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const Symbol = symbols.Symbol;
const Environment = symbols.Environment;

pub const Expansion = struct {
    parent: ?*Expansion,
    definition: *ModuleGraph.Unit,
    definition_body: Span,
    definition_locals: std.AutoHashMapUnmanaged(usize, Symbol),
    insertion_position: usize,
    environment: *Environment,
    invocation_span: Span,
    scope: Parser.ScopeId,
    locals: std.AutoHashMapUnmanaged(usize, Symbol),
    body: []const *ast.Stmt,
    insertion_parent: ?*Expansion,
    inserted: bool = false,
};

pub fn compileInsertion(self: *Compiler, context: *Context, expected: ?Type, comptime value_mode: bool, span: Span) anyerror!(if (value_mode) Context.Ref else void) {
    const insertion = context.insertion orelse return self.fail(span, "'...' requires an expand_block definition", .{});
    const owner = self.environment;
    const locals = context.locals;
    const pending = context.insertion;
    defer {
        self.environment = owner;
        context.locals = locals;
        context.insertion = pending;
    }
    self.environment = insertion.environment;
    context.locals = insertion.locals;
    context.insertion = insertion.insertion_parent;
    const result = if (value_mode)
        try statements.compileBodyValue(self, context, insertion.body, expected, insertion.invocation_span)
    else
        try statements.compileStatements(self, context, insertion.body);
    insertion.inserted = true;
    return result;
}

pub fn compileExpansion(self: *Compiler, context: *Context, invocation: @FieldType(@FieldType(ast.Expr, "value"), "expansion"), expected: ?Type, span: Span) anyerror!Context.Ref {
    const definition = invocation.definition.value.expand_block;
    const caller = self.environment;
    const caller_locals = context.locals;
    const parent_expansion = context.expansion;
    const parent_insertion = context.insertion;
    defer {
        self.environment = caller;
        context.locals = caller_locals;
        context.expansion = parent_expansion;
        context.insertion = parent_insertion;
    }
    const owner = self.build.environments[invocation.module];
    if (owner != caller) {
        const resolver = caller.unit.resolverAt(span.start);
        const scope = caller.unit.scopeAt(span.start);
        const initializer = if (invocation.name.namespace) |namespace|
            resolver.namespaceInitializer(scope, namespace[0 .. std.mem.findScalar(u8, namespace, '.') orelse namespace.len])
        else if (resolver.callable(scope, invocation.name.name).member) |member|
            (if (member.initializer == std.math.maxInt(u32)) null else member.initializer)
        else
            null;
        try context.checkImport(invocation.module, initializer, span);
    }
    self.environment = owner;
    const params = definition.params;
    const layout = ast.ParameterLayout.init(params);
    const fixed = layout.fixed();
    const kinds = try self.build.syntax_allocator.alloc(Type, params.len);
    const names = try self.build.syntax_allocator.alloc([]const u8, fixed);
    const defaults = try self.build.syntax_allocator.alloc(?Value, fixed);
    @memset(defaults, null);
    for (names, 0..) |*name, i| name.* = layout.at(i).name;
    var order = try calls.ArgumentOrder.init(self, .{
        .names = names,
        .kinds = kinds[0..fixed],
        .positional_count = layout.positional,
        .defaults = defaults,
        .variadic = if (layout.rest != null) .any else null,
    }, .expansion, invocation.args, invocation.argument_names);
    for (params, 0..) |param, i| {
        const slot = layout.slot(i);
        kinds[slot] = try self.typeOf(param.annotation.?);
        if (param.variadic) {
            order.binding.params.variadic = kinds[slot];
        } else if (param.default) |expression| {
            const emit = !context.type_only and order.binding.slots[slot] == .empty;
            const allocator = if (emit) context.payloadAllocator() else self.build.syntax_allocator;
            defaults[slot] = try evaluation.constantValue(self, allocator, expression, params);
            try self.require(kinds[slot], defaults[slot].?.valueType(), expression.span);
        }
    }
    self.environment = caller;
    var bound = try order.compile(self, context, definition.name, invocation.args, null, span);
    if (layout.rest != null) {
        const rest = bound.suffix(try self.narrow(fixed, span));
        bound.append(try context.fixed(.{ .op = .make_list, .a = rest.len }, rest, span));
    }
    // Reverse the window so slot zero is checked and assigned first.
    if (params.len > 1) {
        const slots = try self.build.syntax_allocator.alloc(u32, params.len);
        for (slots, 0..) |*slot, i| slot.* = @intCast(params.len - 1 - i);
        const index = try context.argumentBinding(slots, span);
        bound = (try context.emit(.{ .op = .bind_arguments, .a = index, .b = bound.len }, bound, span)).values;
    }
    self.environment = owner;
    context.locals = .{};
    for (0..params.len) |slot| {
        const param = layout.at(slot);
        try symbols.declareLocal(self, context, param.name, if (param.variadic) .list else kinds[slot], false, param.span);
        const local = context.locals.get(param.span.start).?;
        const store = try context.effect(.{ .op = .store_local, .a = local.index }, bound.suffix(bound.len - 1), span);
        try context.establish(try context.writeDemand(), .{ .local = true, .symbol = local }, local.kind);
        if (!context.type_only) context.code.items(.location)[store].module = caller.module_index;
    }
    const declared_result: ?Type = if (definition.result) |annotation| try self.typeOfInContext(context, annotation) else null;
    try symbols.collectLocals(self, context, definition.body);
    var scope_id: Parser.ScopeId = 0;
    for (owner.unit.headers.expansions) |header| if (header.statement == invocation.definition) {
        scope_id = header.scope;
        break;
    };
    var expansion: Expansion = .{
        .parent = parent_expansion,
        .definition = owner.unit,
        .definition_body = owner.unit.headers.scopes[scope_id].body,
        .definition_locals = context.locals,
        .insertion_position = owner.unit.headers.scopes[scope_id].insertion.?,
        .environment = caller,
        .invocation_span = span,
        .scope = invocation.scope,
        .locals = caller_locals,
        .body = invocation.body,
        .insertion_parent = parent_insertion,
    };
    context.expansion = &expansion;
    context.insertion = &expansion;
    const result = try statements.compileBodyValue(self, context, definition.body, declared_result orelse expected, invocation.definition.span);
    if (declared_result) |res| try self.require(res, result.kind, definition.result.?.span);
    return if (statements.templateReachesInsertion(definition.body) and statements.definitelyExits(invocation.body)) result.as(.any) else result;
}
