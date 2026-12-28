//! Call-site monomorphization for unannotated-parameter functions, compile-time
//! `type(expr)` evaluation, and shared function-body/default-expression lowering.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const function_types = @import("../function_types.zig");
const Type = bc.Type;
const Span = source.Span;
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const symbols = @import("symbols.zig");
const declarations = @import("declarations.zig");
const statements = @import("statements.zig");
const expressions = @import("expressions.zig");
const defaults = @import("template_defaults.zig");
const Pool = @import("Pool.zig");
const typst = @import("typst.zig");
const definitelyReturns = statements.definitelyReturns;

pub const max_instantiation_depth = 64;
pub const max_specializations_per_template = 256;

pub const Specialization = struct {
    /// Concrete type per parameter slot (fixed slots, plus variadic element type if variadic).
    key: []const Type,
    template: u32,
    descriptor: bc.Function,
    availability: symbols.Availability = .{},
    signature: union(enum) { resolving, inferring, waiting: symbols.Dependency, resolved } = .resolving,
    index: ?u32 = null,
    body: ?Context.Body = null,
    pool: Pool = .{},

    /// A type query and a discarded default can both require full inference.
    /// Only a real caller takes ownership of the code. Reserve the index
    /// before following captured edges, including references back to us.
    pub fn publish(self: *Specialization, compiler: *Compiler) anyerror!u32 {
        if (self.index) |index| return index;
        std.debug.assert(self.signature == .resolved or self.signature == .waiting);
        const template = &compiler.build.templates.items[self.template];
        const previous = compiler.enter(compiler.build.environments[template.module]);
        defer compiler.environment = previous;
        var function = self.descriptor;
        function.parameters = try compiler.allocator.dupe(Type, function.parameters);
        function.parameter_names = try compiler.allocator.dupe([]const u8, function.parameter_names);
        function.defaults = &.{};
        function.default_functions = &.{};
        const index = try compiler.addFunction(function);
        self.index = index;
        try defaults.publish(compiler, template, self.descriptor, index - compiler.function_base);
        try compiler.pending_bodies.append(compiler.build.syntax_allocator, .{ .function = index, .source = .{ .instance = self } });
        return index;
    }

    pub fn install(self: *Specialization, compiler: *Compiler) !void {
        if (self.body == null) try lowerInstance(compiler, self, self.descriptor.span);
        const body = self.body.?;
        try self.pool.publish(compiler, body.code, body.locations);
        body.install(compiler, self.index.? - compiler.function_base);
    }
};

pub const Template = struct {
    module: u32,
    statement: *ast.Stmt,
    parameters: ?*const @import("template_calls.zig").TemplateParams = null,
    resolving_parameters: bool = false,
    defaults: defaults.Defaults = .pending,
    default_availability: symbols.Availability = .{},
    specializations: std.ArrayList(*Specialization) = .empty,
};

/// Evaluate the static type of `expr` without emitting bytecode. A nested
/// specialization can finish inference here and wait for a real caller.
pub fn evalTypeOf(self: *Compiler, context: ?*Context, expr: *ast.Expr) anyerror!Type {
    var query: symbols.Inference = .{};
    query.begin(self);
    defer query.end(self, .dependent);
    var scratch = Context.init(self, false, false, .any);
    scratch.type_only = true;
    scratch.block_depth = 1;
    if (context) |ctx| {
        scratch.expansion = ctx.expansion;
        scratch.uses = ctx.uses;
        scratch.shared_locals = @min(ctx.shared_locals, ctx.local_types.items.len);
        scratch.demand = ctx.demand;
        scratch.locals = try ctx.locals.clone(self.build.syntax_allocator);
        try scratch.local_types.appendSlice(self.build.syntax_allocator, ctx.local_types.items);
        scratch.type_env.restore(try ctx.type_env.snapshot(self.build.syntax_allocator));
    }
    var decls: symbols.Declarations = .{ .compiler = self, .context = &scratch };
    try ast_walk.walk(&decls, .{ .expression = expr });
    const value = try expressions.compileExpression(self, &scratch, expr);
    // A provisional result can stay inside a body which will be retried.
    // Never intern it as the type of a permanent declaration.
    if (query.parent == null or self.visibility == .header) {
        if (query.waiting) |dep| return dep.unknown(self);
    }
    return value.kind;
}

/// A declared result allows references to globals still being inferred.
/// An unannotated default must establish its own type from known operands.
pub fn compileDefaultBody(
    self: *Compiler,
    expression: *ast.Expr,
    kind: ?Type,
    span: Span,
    pool: ?*Pool,
) anyerror!struct { body: Context.Body, kind: Type, deferred: bool } {
    var inference: symbols.Inference = .{};
    inference.begin(self);
    defer inference.end(self, if (kind == null) .signature else .independent);
    var context = Context.init(self, false, false, kind orelse .any);
    context.pending = pool;
    context.require_known_globals = kind == null;
    var decls: symbols.Declarations = .{ .compiler = self, .context = &context };
    try ast_walk.walk(&decls, .{ .expression = expression });
    const actual = try expressions.compileExpressionWithExpected(self, &context, expression, kind);
    if (kind) |expected| {
        try self.require(expected, actual.kind, expression.span);
    } else if (inference.waiting) |dep| return dep.unknown(self);
    try typst.checkTypstReads(self, &context);
    _ = try context.effect(.{ .op = .return_value }, actual.window(), span);
    return .{ .body = context.finish(), .kind = actual.kind, .deferred = inference.waiting != null };
}

/// Compile a function body into `context` (whose parameter locals are already
/// declared), supporting `void`, explicit `T` / `type(expr)`, and inferred `-> _`.
pub fn compileFunctionBody(
    self: *Compiler,
    context: *Context,
    statement: *ast.Stmt,
    known_result: ?Type,
) anyerror!Type {
    const function = statement.value.function;
    try symbols.collectLocals(self, context, function.body);

    const inferring = known_result == null;
    const expected = known_result orelse Type.any;
    context.infer_result = inferring;
    context.inferred_result = null;
    context.result = expected;

    if (!inferring and expected.is(.unit)) {
        try statements.compileStatements(self, context, function.body);
        try typst.checkTypstReads(self, context);
        if (!definitelyReturns(function.body)) {
            const unit = try context.constant(.unit, statement.span);
            _ = try context.effect(.{ .op = .return_value }, unit.window(), statement.span);
        }
        return Type.unit;
    }

    if (definitelyReturns(function.body)) {
        try statements.compileStatements(self, context, function.body);
        try typst.checkTypstReads(self, context);
        return if (inferring) context.inferred_result.? else expected;
    }

    if (function.body.len != 0 and statements.isValueStatement(function.body[function.body.len - 1])) {
        const last = function.body[function.body.len - 1];
        try statements.compileStatements(self, context, function.body[0 .. function.body.len - 1]);
        context.block_depth += 1;
        const actual = try expressions.compileExpressionWithExpected(self, context, last.value.expression, if (inferring) null else expected);
        context.block_depth -= 1;
        const final_type = if (inferring)
            joinResult(self.build.function_types.items, context.inferred_result, actual.kind)
        else blk: {
            try self.require(expected, actual.kind, last.span);
            break :blk expected;
        };
        _ = try context.effect(.{ .op = .return_value }, actual.window(), last.span);
        try typst.checkTypstReads(self, context);
        return final_type;
    }

    try statements.compileStatements(self, context, function.body);
    try typst.checkTypstReads(self, context);
    if (inferring) {
        if (context.inferred_result) |returned| if (!returned.is(.unit)) {
            return self.fail(statement.span, "function '{s}' may finish without returning {f}", .{ function.name, self.fmtType(returned) });
        };
        const unit = try context.constant(.unit, statement.span);
        _ = try context.effect(.{ .op = .return_value }, unit.window(), statement.span);
        return Type.unit;
    }
    return self.fail(statement.span, "function '{s}' may finish without returning {f}", .{ function.name, self.fmtType(expected) });
}

pub fn joinResult(table: []const function_types.FunctionType, previous: ?Type, actual: Type) Type {
    return if (previous) |prev| function_types.joinType(table, prev, actual, null) else actual;
}

/// Instantiate (or reuse cached specialization of) template `template_id` for
/// the concrete slot types `slot_types` (fixed slots + variadic element type).
pub fn instantiate(self: *Compiler, template_id: u32, slot_types: []const Type, call_span: Span) anyerror!*Specialization {
    const template = &self.build.templates.items[template_id];
    const statement = template.statement;
    const function = statement.value.function;

    for (template.specializations.items) |spec| {
        if (!sameKey(spec.key, slot_types)) continue;
        try template.default_availability.reuse(self);
        try spec.availability.reuse(self);
        return switch (spec.signature) {
            .resolved => spec,
            .waiting => |dep| blk: {
                if (dep.ready(self)) try lowerInstance(self, spec, call_span) else dep.observe(self);
                break :blk spec;
            },
            .inferring => declarations.recursiveInference(self, call_span, function.name),
            .resolving => if (template.defaults == .resolving)
                self.fail(call_span, "cyclic type dependency in defaults of '{s}'", .{function.name})
            else
                self.fail(call_span, "cyclic type dependency in signature of '{s}'", .{function.name}),
        };
    }

    if (template.specializations.items.len >= max_specializations_per_template)
        return self.fail(call_span, "too many polymorphic instantiations ({d}) of '{s}'", .{ max_specializations_per_template, function.name });

    const syntax = self.build.syntax_allocator;
    const info = template.parameters.?;
    const layout = info.layout;
    var parameters = slot_types;
    var parameter_names = info.names;
    if (layout.rest) |rest| {
        const types = try syntax.dupe(Type, slot_types);
        types[layout.fixed()] = .list;
        parameters = types;
        const names = try syntax.alloc([]const u8, function.params.len);
        @memcpy(names[0..layout.fixed()], info.names);
        names[layout.fixed()] = function.params[rest].name;
        parameter_names = names;
    }

    // Slot types and the descriptor live in syntax. The stable address
    // survives nested instantiations and growth of either lookup table.
    const instance = try syntax.create(Specialization);
    instance.* = .{ .template = template_id, .key = slot_types, .descriptor = .{
        .module = template.module,
        .name = function.name,
        .code = &.{},
        .parameters = parameters,
        .parameter_names = parameter_names,
        .positional_count = layout.positional,
        .variadic = info.declared_variadic,
        .result = .unit,
        .local_types = &.{},
        .span = statement.span,
    } };
    try template.specializations.append(syntax, instance);

    try lowerInstance(self, instance, call_span);
    return instance;
}

fn lowerInstance(self: *Compiler, instance: *Specialization, call_span: Span) anyerror!void {
    const template = &self.build.templates.items[instance.template];
    const statement = template.statement;
    const function = statement.value.function;
    if (self.instantiation_depth >= max_instantiation_depth)
        return self.fail(call_span, "polymorphic instantiation depth exceeds {d} for '{s}'", .{ max_instantiation_depth, function.name });

    const saved_env = self.enter(self.build.environments[template.module]);
    const visibility = self.visibility;
    self.visibility = .script;
    self.instantiation_depth += 1;
    defer {
        self.environment = saved_env;
        self.visibility = visibility;
        self.instantiation_depth -= 1;
    }

    if (instance.signature == .resolving) {
        try defaults.describe(self, template, &instance.descriptor, call_span);
    } else {
        instance.signature = .resolving;
    }

    // Declare parameter locals before resolving `-> type(expr)` so parameters are in scope.
    var inference: symbols.Inference = .{};
    inference.begin(self);
    defer inference.end(self, .dependent);
    var context = Context.init(self, false, true, .unit);
    context.pending = &instance.pool;
    try declarations.declareParameters(self, &context, template.parameters.?.layout, instance.descriptor.parameters);

    const known_result: ?Type = if (function.result) |ann| switch (ann.value) {
        .inferred => null,
        else => try self.typeOfInContext(&context, ann),
    } else Type.unit;
    if (known_result) |res| instance.descriptor.result = res;
    const stable_result = known_result != null and inference.waiting == null;
    // A declared result depends on its own type expression. Only an
    // inferred result also inherits the demands of the body below.
    const contract = inference;
    defer if (stable_result) {
        inference = contract;
    };
    instance.availability = contract.availability;
    instance.signature = if (known_result != null) .resolved else .inferring;

    instance.descriptor.result = try compileFunctionBody(self, &context, statement, known_result);
    if (inference.waiting) |dep| {
        // An explicit contract can be used independently of an unfinished
        // body. An inferred result also makes its caller provisional.
        if (!stable_result) instance.signature = .{ .waiting = dep };
        instance.pool = .{};
        return;
    }
    instance.body = context.finish();
    if (!stable_result) instance.availability = inference.availability;
    instance.signature = .resolved;
    if (instance.index) |index| self.output.items[index - self.function_base].result = instance.descriptor.result;
}

fn sameKey(a: []const Type, b: []const Type) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}
