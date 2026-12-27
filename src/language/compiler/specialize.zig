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
    function: u32,
    signature: enum { resolving, inferring, resolved } = .resolving,
};

pub const Template = struct {
    module: u32,
    statement: *ast.Stmt,
    parameters: ?*const @import("template_calls.zig").TemplateParams = null,
    resolving_parameters: bool = false,
    defaults: defaults.Defaults = .pending,
    specializations: std.ArrayList(Specialization) = .empty,
};

/// Evaluate the static type of `expr` in `context` without emitting bytecode
/// or mutating shared pools / module state. Nested instantiations or on-demand
/// compilations triggered inside `expr` run with `type_only = false` and retain
/// their emitted pools intact.
pub fn evalTypeOf(self: *Compiler, context: ?*Context, expr: *ast.Expr) anyerror!Type {
    var scratch = Context.init(self, false, false, .any);
    scratch.type_only = true;
    scratch.block_depth = 1;
    if (context) |ctx| {
        scratch.expansion = ctx.expansion;
        scratch.locals = try ctx.locals.clone(self.build.syntax_allocator);
        try scratch.local_types.appendSlice(self.build.syntax_allocator, ctx.local_types.items);
        scratch.type_env.restore(try ctx.type_env.snapshot(self.build.syntax_allocator));
    }
    var decls: symbols.Declarations = .{ .compiler = self, .context = &scratch };
    try ast_walk.walk(&decls, .{ .expression = expr });
    return (try expressions.compileExpression(self, &scratch, expr)).kind;
}

/// A declared result allows references to globals still being inferred.
/// An unannotated default must establish its own type from known operands.
pub fn compileDefaultBody(
    self: *Compiler,
    expression: *ast.Expr,
    kind: ?Type,
    span: Span,
    pool: ?*Pool,
) anyerror!struct { body: Context.Body, kind: Type } {
    var context = Context.init(self, false, false, kind orelse .any);
    context.pending = pool;
    context.require_known_globals = kind == null;
    var decls: symbols.Declarations = .{ .compiler = self, .context = &context };
    try ast_walk.walk(&decls, .{ .expression = expression });
    const actual = try expressions.compileExpressionWithExpected(self, &context, expression, kind);
    if (kind) |expected| try self.require(expected, actual.kind, expression.span);
    try typst.checkTypstReads(self, &context);
    _ = try context.effect(.{ .op = .return_value }, actual.window(), span);
    return .{ .body = context.finish(), .kind = actual.kind };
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
pub fn instantiate(self: *Compiler, template_id: u32, slot_types: []const Type, call_span: Span) anyerror!u32 {
    const template = &self.build.templates.items[template_id];
    const statement = template.statement;
    const function = statement.value.function;

    for (template.specializations.items) |spec| {
        if (!sameKey(spec.key, slot_types)) continue;
        return switch (spec.signature) {
            .resolved => spec.function,
            .inferring => declarations.recursiveInference(self, call_span, function.name),
            .resolving => if (template.defaults == .resolving)
                self.fail(call_span, "cyclic type dependency in defaults of '{s}'", .{function.name})
            else
                self.fail(call_span, "cyclic type dependency in signature of '{s}'", .{function.name}),
        };
    }

    if (self.instantiation_depth >= max_instantiation_depth)
        return self.fail(call_span, "polymorphic instantiation depth exceeds {d} for '{s}'", .{ max_instantiation_depth, function.name });
    if (template.specializations.items.len >= max_specializations_per_template)
        return self.fail(call_span, "too many polymorphic instantiations ({d}) of '{s}'", .{ max_specializations_per_template, function.name });

    const memory = self.allocator;
    const syntax = self.build.syntax_allocator;
    const key = try syntax.dupe(Type, slot_types);

    const parameters = try memory.alloc(Type, function.params.len);
    const parameter_names = try memory.alloc([]const u8, function.params.len);
    var variadic: ?Type = null;
    const layout = template.parameters.?.layout;
    for (0..function.params.len) |slot| {
        const param = layout.at(slot);
        parameter_names[slot] = param.name;
        if (param.variadic) {
            parameters[slot] = .list;
            variadic = key[slot];
        } else {
            parameters[slot] = key[slot];
        }
    }

    const fn_index = try self.addFunction(.{
        .module = template.module,
        .name = function.name,
        .code = &.{},
        .parameters = parameters,
        .parameter_names = parameter_names,
        .positional_count = layout.positional,
        .variadic = variadic,
        .result = .unit,
        .local_types = &.{},
        .span = statement.span,
    });

    const spec_index = template.specializations.items.len;
    try template.specializations.append(syntax, .{
        .key = key,
        .function = fn_index,
    });

    const saved_env = self.environment;
    self.environment = self.build.environments[template.module];
    self.instantiation_depth += 1;
    defer {
        self.environment = saved_env;
        self.instantiation_depth -= 1;
    }

    const out_index = fn_index - self.function_base;
    try defaults.publish(self, template, parameters, out_index, call_span);

    // Declare parameter locals before resolving `-> type(expr)` so parameters are in scope.
    var context = Context.init(self, false, true, .unit);
    try declarations.declareParameters(self, &context, layout, parameters);

    const known_result: ?Type = if (function.result) |ann| switch (ann.value) {
        .inferred => null,
        else => try self.typeOfInContext(&context, ann),
    } else Type.unit;
    if (known_result) |res| self.output.items[out_index].result = res;
    template.specializations.items[spec_index].signature = if (known_result != null) .resolved else .inferring;

    const final_result = try compileFunctionBody(self, &context, statement, known_result);
    self.output.items[out_index].result = final_result;
    context.finish().install(self, out_index);
    template.specializations.items[spec_index].signature = .resolved;
    return fn_index;
}

fn sameKey(a: []const Type, b: []const Type) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}
