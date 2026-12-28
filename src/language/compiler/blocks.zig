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

pub const Scope = struct {
    environment: *Environment,
    locals: @FieldType(Context, "locals"),
    expansion: ?*Expansion,
    insertion: ?*Expansion,

    pub fn save(ctx: *Context) Scope {
        return .{ .environment = ctx.compiler.environment, .locals = ctx.locals, .expansion = ctx.expansion, .insertion = ctx.insertion };
    }

    pub fn restore(self: Scope, ctx: *Context) void {
        ctx.compiler.environment = self.environment;
        ctx.locals = self.locals;
        ctx.expansion = self.expansion;
        ctx.insertion = self.insertion;
    }
};

const Invocation = @FieldType(@FieldType(ast.Expr, "value"), "expansion");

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
    first_write: u32,
    inserted: bool = false,

    /// Both lowering and effect discovery enter the same definition and
    /// reconnect the insertion with the invocation's lexical bindings.
    pub fn open(expansion: *Expansion, context: *Context, saved: Scope, invocation: Invocation, span: Span) void {
        const owner = context.compiler.environment;
        const caller = saved.environment;
        var scope_id: Parser.ScopeId = 0;
        for (owner.unit.headers.expansions) |header| if (header.statement == invocation.definition) {
            scope_id = header.scope;
            break;
        };
        expansion.* = .{
            .parent = saved.expansion,
            .definition = owner.unit,
            .definition_body = owner.unit.headers.scopes[scope_id].body,
            .definition_locals = context.locals,
            .insertion_position = owner.unit.headers.scopes[scope_id].insertion.?,
            .environment = caller,
            .invocation_span = span,
            .scope = invocation.scope,
            .locals = saved.locals,
            .body = invocation.body,
            .insertion_parent = saved.insertion,
            .first_write = @import("ValueUses.zig").boundary(context),
        };
        context.expansion = expansion;
        context.insertion = expansion;
    }

    /// An insertion sees its caller's names, also when a surrounding
    /// template loop inspects writes before lowering its first iteration.
    pub fn enter(self: *Expansion, context: *Context) Scope {
        const scope = Scope.save(context);
        context.compiler.environment = self.environment;
        context.locals = self.locals;
        context.insertion = self.insertion_parent;
        return scope;
    }
};

pub fn compileInsertion(self: *Compiler, context: *Context, expected: ?Type, comptime value_mode: bool, span: Span) anyerror!(if (value_mode) Context.Ref else void) {
    const insertion = context.insertion orelse return self.fail(span, "'...' requires an expand_block definition", .{});
    if (context.uses) |uses| uses.escape(insertion.first_write);
    const scope = insertion.enter(context);
    defer scope.restore(context);
    const result = if (value_mode)
        try statements.compileBodyValue(self, context, insertion.body, expected, insertion.invocation_span)
    else
        try statements.compileStatements(self, context, insertion.body);
    insertion.inserted = true;
    return result;
}

pub fn compileExpansion(self: *Compiler, context: *Context, invocation: Invocation, expected: ?Type, span: Span) anyerror!Context.Ref {
    const definition = invocation.definition.value.expand_block;
    const saved = Scope.save(context);
    defer saved.restore(context);
    const caller = saved.environment;
    const owner = &self.build.environments[invocation.module];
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
    const scratch = context.localAllocator();
    const kinds = try scratch.alloc(Type, params.len);
    // Reserve parameter definitions before checking annotations. The
    // inserted body or a later store can need a parameter independently
    // of the expansion's own result.
    const writes = if (context.entry and (context.uses != null or self.projection != null))
        try scratch.alloc(@import("ValueUses.zig").Demand, params.len)
    else
        null;
    const names = try scratch.alloc([]const u8, fixed);
    const defaults = try scratch.alloc(?Value, fixed);
    @memset(defaults, null);
    for (names, 0..) |*name, i| name.* = layout.at(i).name;
    var order = try calls.ArgumentOrder.init(context, .{
        .names = names,
        .kinds = kinds[0..fixed],
        .positional_count = layout.positional,
        .defaults = defaults,
        .variadic = if (layout.rest != null) .any else null,
    }, .expansion, invocation.args, invocation.argument_names);
    for (params, 0..) |*param, i| {
        const slot = layout.slot(i);
        const write = try context.writeDemand(.{ .parameter = param });
        if (writes) |items| items[slot] = write;
        kinds[slot] = if (context.type_only and self.projection != null and self.projection.?.discarded(write))
            .any
        else
            try self.typeOf(param.annotation.?);
        if (param.variadic) {
            order.binding.params.variadic = kinds[slot];
        } else if (param.default) |expression| {
            const emit = !context.type_only and order.binding.slots[slot] == .empty;
            const allocator = if (emit) context.payloadAllocator() else scratch;
            defaults[slot] = try evaluation.constantValue(self, allocator, expression, params);
            try self.require(kinds[slot], defaults[slot].?.valueType(), expression.span);
        }
    }
    self.environment = caller;
    var bound = args: {
        const parent = context.suspendResult();
        defer parent.restore(context);
        context.demand = .effects;
        break :args try order.compile(context, definition.name, invocation.args, null, span);
    };
    if (order.binding.params.variadic) |element| {
        const declaration: bc.Binding = .{
            .kind = element,
            .fixed = .{ .base = try self.narrow(context.local_types.items.len, span), .len = try self.narrow(fixed, span) },
        };
        const index = try context.immediate(context.code.len, .{ .declaration = declaration }, span);
        _ = try context.effect(.{ .op = .bind_parameters, .a = index, .b = bound.len }, bound, span);
    } else if (params.len > 1) {
        // Reverse the window so slot zero is checked and assigned first.
        const slots = try scratch.alloc(u32, params.len);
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
        if (layout.rest == null) {
            const store = try context.effect(.{ .op = .store_local, .a = local.index }, bound.suffix(bound.len - 1), span);
            if (!context.type_only) context.code.items(.location)[store].module = caller.module_index;
        }
        try context.establish(if (writes) |items| items[slot] else .value, .{ .local = true, .symbol = local }, local.kind);
    }
    const declared_result: ?Type = if (definition.result) |annotation| try self.typeOfInContext(context, annotation) else null;
    try symbols.collectLocals(self, context, definition.body);
    var expansion: Expansion = undefined;
    expansion.open(context, saved, invocation, span);
    const parent = if (declared_result != null) context.suspendResult() else null;
    defer if (parent) |consumer| consumer.restore(context);
    if (declared_result != null) context.demand = .effects;
    const result = try statements.compileBodyValue(self, context, definition.body, declared_result orelse expected, invocation.definition.span);
    if (declared_result) |res| try self.requireValue(res, result, definition.result.?.span);
    if (statements.templateReachesInsertion(definition.body) and statements.definitelyExits(invocation.body)) return result.as(.any);
    const kind = declared_result orelse return result;
    // A matching static type alone does not prove a completed assignment.
    // Joins can retain an int in a float and a load can borrow a host value.
    if (result.origin) |origin| if (kind.eql(result.kind)) {
        if (origin == .constant) return result;
        if (origin == .register) {
            const op = context.code.items(.instruction)[origin.register].op;
            if (op == .call or op == .finish_result) return result;
        }
    };
    self.environment = caller;
    return @import("expressions.zig").finishResult(context, result, kind, span);
}
