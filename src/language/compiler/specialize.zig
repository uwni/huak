//! Call-site monomorphization for unannotated-parameter functions, compile-time
//! `type(expr)` evaluation, and shared function-body lowering (including `-> _`).
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const Type = bc.Type;
const Value = bc.Value;
const Span = source.Span;
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const symbols = @import("symbols.zig");
const statements = @import("statements.zig");
const expressions = @import("expressions.zig");
const evaluation = @import("evaluation.zig");
const typst = @import("typst.zig");
const DefaultReferences = evaluation.DefaultReferences;
const definitelyReturns = statements.definitelyReturns;

pub const max_instantiation_depth = 64;
pub const max_specializations_per_template = 256;

pub const Specialization = struct {
    /// Concrete type per parameter slot (fixed slots, plus variadic element type if variadic).
    key: []const Type,
    function: u32,
    result: ?Type = null,
    compiling: bool = false,
};

pub const Template = struct {
    module: u32,
    statement: *ast.Stmt,
    specializations: std.ArrayList(Specialization) = .empty,
};

pub const Instantiated = struct {
    function: u32,
    result: Type,
};

/// Evaluate the static type of `expr` in `context` without emitting bytecode
/// into the caller or mutating compiler pools / TypeEnv.
pub fn evalTypeOf(self: *Compiler, context: ?*Context, expr: *ast.Expr) anyerror!Type {
    const saved_constants = self.constants.items.len;
    const saved_arg_names = self.build.argument_names.items.len;
    const saved_arg_bindings = self.build.argument_bindings.items.len;
    defer {
        self.constants.items.len = saved_constants;
        self.build.argument_names.items.len = saved_arg_names;
        self.build.argument_bindings.items.len = saved_arg_bindings;
    }
    var scratch = Context.init(self, context == null, false, .any);
    scratch.type_only = true;
    if (context) |ctx| {
        scratch.entry = ctx.entry;
        scratch.expansion = ctx.expansion;
        scratch.insertion = ctx.insertion;
        scratch.locals = try ctx.locals.clone(self.build.syntax_allocator);
        try scratch.local_types.appendSlice(self.build.syntax_allocator, ctx.local_types.items);
        scratch.type_env.restore(try ctx.type_env.snapshot(self.build.syntax_allocator));
    }
    return expressions.compileExpression(self, &scratch, expr);
}

/// Compile a function body into `context` (whose parameter locals are already
/// declared), supporting `void`, explicit `T` / `type(expr)`, and inferred `-> _`.
pub fn compileFunctionBody(
    self: *Compiler,
    context: *Context,
    statement: *ast.Stmt,
    result_annotation: ?ast.Annotation,
    known_result: ?Type,
) anyerror!Type {
    const function = statement.value.function;
    try symbols.collectLocals(self, context, function.body);

    const inferring = result_annotation != null and result_annotation.?.value == .inferred;
    if (inferring) {
        context.infer_result = true;
        context.inferred_result = null;
        context.result = .any;
        if (definitelyReturns(function.body)) {
            try statements.compileStatements(self, context, function.body);
            try typst.checkTypstReads(self, context);
            return context.inferred_result orelse .unit;
        } else if (function.body.len != 0 and statements.isValueStatement(function.body[function.body.len - 1])) {
            const last = function.body[function.body.len - 1];
            try statements.compileStatements(self, context, function.body[0 .. function.body.len - 1]);
            context.block_depth += 1;
            const actual = try expressions.compileExpression(self, context, last.value.expression);
            context.block_depth -= 1;
            const final_type = joinResult(context.inferred_result, actual);
            _ = try context.emit(.return_value, 0, 0, last.span);
            try typst.checkTypstReads(self, context);
            return final_type;
        } else {
            try statements.compileStatements(self, context, function.body);
            try typst.checkTypstReads(self, context);
            if (context.inferred_result) |returned| if (!returned.is(.unit)) {
                return self.fail(statement.span, "function '{s}' may finish without returning {f}", .{ function.name, self.fmtType(returned) });
            };
            try context.constant(.unit, statement.span);
            _ = try context.emit(.return_value, 0, 0, statement.span);
            return .unit;
        }
    }

    const result = known_result orelse Type.unit;
    context.result = result;
    if (result.is(.unit)) {
        try statements.compileStatements(self, context, function.body);
        try typst.checkTypstReads(self, context);
        if (!definitelyReturns(function.body)) {
            try context.constant(.unit, statement.span);
            _ = try context.emit(.return_value, 0, 0, statement.span);
        }
    } else if (definitelyReturns(function.body)) {
        try statements.compileStatements(self, context, function.body);
        try typst.checkTypstReads(self, context);
    } else if (function.body.len != 0 and statements.isValueStatement(function.body[function.body.len - 1])) {
        const last = function.body[function.body.len - 1];
        try statements.compileStatements(self, context, function.body[0 .. function.body.len - 1]);
        context.block_depth += 1;
        const actual = try expressions.compileExpressionWithExpected(self, context, last.value.expression, result);
        context.block_depth -= 1;
        try self.require(result, actual, last.span);
        _ = try context.emit(.return_value, 0, 0, last.span);
        try typst.checkTypstReads(self, context);
    } else {
        try statements.compileStatements(self, context, function.body);
        try typst.checkTypstReads(self, context);
        return self.fail(statement.span, "function '{s}' may finish without returning {f}", .{ function.name, self.fmtType(result) });
    }
    return result;
}

pub fn joinResult(previous: ?Type, actual: Type) Type {
    return if (previous) |prev| Type.join(prev, actual) else actual;
}

/// Instantiate (or reuse cached specialization of) template `template_id` for
/// the concrete slot types `slot_types` (fixed slots + variadic element type).
pub fn instantiate(self: *Compiler, template_id: u32, slot_types: []const Type, call_span: Span) anyerror!Instantiated {
    const template = &self.build.templates.items[template_id];
    const statement = template.statement;
    const function = statement.value.function;

    for (template.specializations.items) |spec| {
        if (!sameKey(spec.key, slot_types)) continue;
        if (spec.compiling) {
            if (spec.result) |known| return .{ .function = spec.function, .result = known };
            return self.fail(call_span, "recursive function '{s}' with inferred return type '_' requires an explicit return type", .{function.name});
        }
        return .{ .function = spec.function, .result = spec.result.? };
    }

    if (self.instantiation_depth >= max_instantiation_depth)
        return self.fail(call_span, "polymorphic instantiation depth exceeds {d} for '{s}'", .{ max_instantiation_depth, function.name });
    if (template.specializations.items.len >= max_specializations_per_template)
        return self.fail(call_span, "too many polymorphic instantiations ({d}) of '{s}'", .{ max_specializations_per_template, function.name });

    const memory = self.allocator;
    const syntax = self.build.syntax_allocator;
    const key = try syntax.dupe(Type, slot_types);
    const fn_index = try self.narrow(self.output.items.len + self.function_base, call_span);

    const parameters = try memory.alloc(Type, function.params.len);
    const parameter_names = try memory.alloc([]const u8, function.params.len);
    var variadic: ?Type = null;
    for (0..function.params.len) |slot| {
        const param = ast.parameterAtSlot(function.params, slot);
        parameter_names[slot] = param.name;
        if (param.variadic) {
            parameters[slot] = .list;
            variadic = key[slot];
        } else {
            parameters[slot] = key[slot];
        }
    }

    try self.output.append(syntax, .{
        .module = template.module,
        .name = function.name,
        .code = &.{},
        .parameters = parameters,
        .parameter_names = parameter_names,
        .positional_count = ast.positionalCount(function.params),
        .variadic = variadic,
        .result = .unit,
        .local_types = &.{},
        .span = statement.span,
    });
    try self.output_locations.append(syntax, &.{});

    const spec_index = template.specializations.items.len;
    try template.specializations.append(syntax, .{
        .key = key,
        .function = fn_index,
        .result = null,
        .compiling = true,
    });

    const saved_env = self.environment;
    self.environment = self.build.environments[template.module];
    self.instantiation_depth += 1;
    defer {
        self.environment = saved_env;
        self.instantiation_depth -= 1;
    }

    // Resolve parameter defaults for this specialization.
    var defaults: []?Value = &.{};
    var default_functions: []?u32 = &.{};
    for (function.params) |param| if (param.default != null) {
        defaults = try memory.alloc(?Value, function.params.len);
        @memset(defaults, null);
        break;
    };
    if (defaults.len != 0) {
        for (function.params, 0..) |param, ast_index| {
            const expression = param.default orelse continue;
            const slot = ast.parameterSlot(function.params, ast_index);
            const expected_slot = parameters[slot];
            var references: DefaultReferences = .{ .compiler = self, .parameters = function.params };
            try ast.walk(&references, .{ .expression = expression });
            if (!references.dynamic) {
                const value = try evaluation.constantValue(self, expression, function.params);
                try self.require(expected_slot, value.valueType(), expression.span);
                defaults[slot] = value;
            } else {
                if (default_functions.len == 0) {
                    default_functions = try memory.alloc(?u32, function.params.len);
                    @memset(default_functions, null);
                }
                const def_index = try self.narrow(self.output.items.len + self.function_base, param.span);
                default_functions[slot] = def_index;
                try self.output.append(syntax, .{
                    .module = template.module,
                    .name = try memory.print("<{s}.{s} default>", .{ function.name, param.name }),
                    .code = &.{},
                    .parameters = &.{},
                    .result = expected_slot,
                    .local_types = &.{},
                    .span = param.span,
                });
                try self.output_locations.append(syntax, &.{});
                var def_ctx = Context.init(self, false, false, expected_slot);
                var decls: symbols.Declarations = .{ .compiler = self, .context = &def_ctx };
                try ast.walk(&decls, .{ .expression = expression });
                const actual = try expressions.compileExpressionWithExpected(self, &def_ctx, expression, expected_slot);
                try self.require(expected_slot, actual, expression.span);
                try typst.checkTypstReads(self, &def_ctx);
                _ = try def_ctx.emit(.return_value, 0, 0, param.span);
                const def_out = def_index - self.function_base;
                try def_ctx.finish(&self.output.items[def_out], &self.output_locations.items[def_out]);
            }
        }
    }
    const out_index = fn_index - self.function_base;
    self.output.items[out_index].defaults = defaults;
    self.output.items[out_index].default_functions = default_functions;

    // Declare parameter locals before resolving `-> type(expr)` so parameters are in scope.
    var context = Context.init(self, false, true, .unit);
    for (0..function.params.len) |slot| {
        const param = ast.parameterAtSlot(function.params, slot);
        try symbols.declareLocal(self, &context, param.name, parameters[slot], false, param.span);
    }

    const known_result: ?Type = if (function.result) |ann| switch (ann.value) {
        .inferred => null,
        else => try self.typeOfInContext(&context, ann),
    } else .unit;
    if (known_result) |res| {
        self.build.templates.items[template_id].specializations.items[spec_index].result = res;
        self.output.items[out_index].result = res;
    }

    const final_result = try compileFunctionBody(self, &context, statement, function.result, known_result);
    self.output.items[out_index].result = final_result;
    try context.finish(&self.output.items[out_index], &self.output_locations.items[out_index]);
    self.build.templates.items[template_id].specializations.items[spec_index].result = final_result;
    self.build.templates.items[template_id].specializations.items[spec_index].compiling = false;
    return .{ .function = fn_index, .result = final_result };
}

fn sameKey(a: []const Type, b: []const Type) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}
