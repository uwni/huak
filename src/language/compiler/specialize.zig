//! Call-site monomorphization for unannotated-parameter functions, compile-time
//! `type(expr)` evaluation, and shared function-body/default-expression lowering.
const std = @import("std");
const ast = @import("../ast.zig");
const ast_walk = @import("../ast_walk.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const function_types = @import("../function_types.zig");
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
    return expressions.compileExpression(self, &scratch, expr);
}

/// Compile a parameter/field default, or just check it against its declared
/// type if the specialization can never use it.
pub fn compileDefaultFunction(
    self: *Compiler,
    expression: *ast.Expr,
    kind: Type,
    function_index: ?u32,
    span: Span,
) anyerror!void {
    var context = Context.init(self, false, false, kind);
    context.type_only = function_index == null;
    var decls: symbols.Declarations = .{ .compiler = self, .context = &context };
    try ast_walk.walk(&decls, .{ .expression = expression });
    const actual = try expressions.compileExpressionWithExpected(self, &context, expression, kind);
    try self.require(kind, actual, expression.span);
    try typst.checkTypstReads(self, &context);
    const index = function_index orelse return;
    _ = try context.emit(.return_value, 0, 0, span);
    const out_index = index - self.function_base;
    try context.finish(&self.output.items[out_index], &self.output_locations.items[out_index]);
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
    const expected: Type = if (inferring) .any else (known_result orelse Type.unit);
    context.infer_result = inferring;
    context.inferred_result = null;
    context.result = expected;

    if (!inferring and expected.is(.unit)) {
        try statements.compileStatements(self, context, function.body);
        try typst.checkTypstReads(self, context);
        if (!definitelyReturns(function.body)) {
            try context.constant(.unit, statement.span);
            _ = try context.emit(.return_value, 0, 0, statement.span);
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
            joinResult(self.build.function_types.items, context.inferred_result, actual)
        else blk: {
            try self.require(expected, actual, last.span);
            break :blk expected;
        };
        _ = try context.emit(.return_value, 0, 0, last.span);
        try typst.checkTypstReads(self, context);
        return final_type;
    }

    try statements.compileStatements(self, context, function.body);
    try typst.checkTypstReads(self, context);
    if (inferring) {
        if (context.inferred_result) |returned| if (!returned.is(.unit)) {
            return self.fail(statement.span, "function '{s}' may finish without returning {f}", .{ function.name, self.fmtType(returned) });
        };
        try context.constant(.unit, statement.span);
        _ = try context.emit(.return_value, 0, 0, statement.span);
        return Type.unit;
    }
    return self.fail(statement.span, "function '{s}' may finish without returning {f}", .{ function.name, self.fmtType(expected) });
}

pub fn joinResult(table: []const function_types.FunctionType, previous: ?Type, actual: Type) Type {
    return if (previous) |prev| function_types.joinType(table, prev, actual, null) else actual;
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

    const resolved_defaults = try resolveSpecializationDefaults(self, template.module, function, parameters);
    const out_index = fn_index - self.function_base;
    self.output.items[out_index].defaults = resolved_defaults.defaults;
    self.output.items[out_index].default_functions = resolved_defaults.default_functions;

    // Declare parameter locals before resolving `-> type(expr)` so parameters are in scope.
    var context = Context.init(self, false, true, .unit);
    for (0..function.params.len) |slot| {
        const param = ast.parameterAtSlot(function.params, slot);
        try symbols.declareLocal(self, &context, param.name, parameters[slot], false, param.span);
    }

    const known_result: ?Type = if (function.result) |ann| switch (ann.value) {
        .inferred => null,
        else => try self.typeOfInContext(&context, ann),
    } else Type.unit;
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

fn resolveSpecializationDefaults(
    self: *Compiler,
    module: u32,
    function: @FieldType(@FieldType(ast.Stmt, "value"), "function"),
    parameters: []const Type,
) !struct { defaults: []?Value, default_functions: []?u32 } {
    const memory = self.allocator;
    const syntax = self.build.syntax_allocator;
    // A specialization can require a previously optional argument. No
    // positional default to its left can then be used. Delay emitting
    // expression functions until the required prefix is known. Named
    // parameters are independent, even when they follow a variadic slot.
    var constants: []?Value = &.{};
    var expressions_pending: std.ArrayList(usize) = .empty;
    var required: usize = 0;
    for (function.params, 0..) |param, ast_index| {
        const expression = param.default orelse continue;
        const slot = ast.parameterSlot(function.params, ast_index);
        const expected_slot = parameters[slot];
        var references: DefaultReferences = .{ .compiler = self, .parameters = function.params };
        try ast_walk.walk(&references, .{ .expression = expression });
        const literal = if (references.dynamic) null else try evaluation.constantValue(self, expression, function.params);
        if (param.annotation == null) {
            const kind = if (literal) |value| value.valueType() else try evalTypeOf(self, null, expression);
            if (!function_types.acceptsType(self.build.function_types.items, expected_slot, kind, true)) {
                if (!param.named) required = slot + 1;
                continue;
            }
        }
        if (literal) |value| {
            try self.require(expected_slot, value.valueType(), expression.span);
            if (constants.len == 0) {
                constants = try memory.alloc(?Value, parameters.len);
                @memset(constants, null);
            }
            constants[slot] = value;
        } else try expressions_pending.append(syntax, slot);
    }
    if (constants.len != 0) @memset(constants[0..required], null);
    var default_functions: []?u32 = &.{};
    for (expressions_pending.items) |slot| {
        const param = ast.parameterAtSlot(function.params, slot);
        if (slot < required) {
            if (param.annotation != null) try compileDefaultFunction(self, param.default.?, parameters[slot], null, param.span);
            continue;
        }
        if (default_functions.len == 0) {
            default_functions = try memory.alloc(?u32, parameters.len);
            @memset(default_functions, null);
        }
        const def_index = try self.narrow(self.output.items.len + self.function_base, param.span);
        default_functions[slot] = def_index;
        try self.output.append(syntax, .{
            .module = module,
            .name = try memory.print("<{s}.{s} default>", .{ function.name, param.name }),
            .code = &.{},
            .parameters = &.{},
            .result = parameters[slot],
            .local_types = &.{},
            .span = param.span,
        });
        try self.output_locations.append(syntax, &.{});
        try compileDefaultFunction(self, param.default.?, parameters[slot], def_index, param.span);
    }
    return .{ .defaults = constants, .default_functions = default_functions };
}

fn sameKey(a: []const Type, b: []const Type) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!x.eql(y)) return false;
    return true;
}
