//! Resolve template parameters for direct calls, target-typed function
//! values, and partial application with .with(...).
const std = @import("std");
const TypeQuery = @import("TypeQuery.zig");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const arguments = @import("../arguments.zig");
const function_types = @import("../function_types.zig");
const Type = bc.Type;
const Span = source.Span;
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const expressions = @import("expressions.zig");
const calls = @import("calls.zig");
const modules = @import("modules.zig");
const specialize = @import("specialize.zig");
const defaults = @import("template_defaults.zig");
const symbols = @import("symbols.zig");
const ungroup = ast.ungroup;

pub const TemplateParams = struct {
    script_use: ?symbols.Dependency,
    availability: symbols.Availability,
    layout: ast.ParameterLayout,
    names: []const []const u8,
    declared_kinds: []const ?Type,
    declared_variadic: ?Type,
    bind_params: arguments.Parameters,
};

pub fn prepareTemplateParams(self: *Compiler, template: *specialize.Template, span: Span) anyerror!*const TemplateParams {
    if (template.parameters) |params| {
        if (params.script_use) |use| try self.visibility.check(self, use);
        try params.availability.reuse(self);
        return params;
    }
    const function = template.statement.value.function;
    if (template.resolving_parameters)
        return (TypeQuery.Cycle{ .span = span, .kind = .signature, .name = function.name }).raise(self);
    if (self.expression_depth != 0) {
        try TypeQuery.run(self, null, .{ .parameters = .{ .template = template, .span = span } });
        return template.parameters.?;
    }
    template.resolving_parameters = true;
    try TypeQuery.enter(self, .{ .parameters = template });
    defer if (TypeQuery.leave(self)) {
        template.resolving_parameters = false;
    };
    const syntax = self.build.syntax_allocator;
    const layout = ast.ParameterLayout.init(function.params);
    const fixed = layout.fixed();

    const names = try syntax.alloc([]const u8, fixed);
    const declared_kinds = try syntax.alloc(?Type, fixed);
    const param_kinds = try syntax.alloc(Type, fixed);
    var declared_variadic: ?Type = null;

    const saved_env = self.enter(&self.build.environments[template.module]);
    defer self.environment = saved_env;
    // Parameter types are shared by every specialization, independently
    // of the body that made the first request.
    var inference: symbols.Inference = .{};
    inference.begin(self);
    defer inference.end(self, .signature);
    const visibility = self.visibility;
    var script_use: ?symbols.Dependency = null;
    if (visibility != .header) self.visibility = .{ .template = &script_use };
    defer self.visibility = visibility;
    for (0..fixed) |slot| {
        const param = layout.at(slot);
        names[slot] = param.name;
        declared_kinds[slot] = if (param.annotation) |ann| try self.typeOf(ann) else null;
        param_kinds[slot] = declared_kinds[slot] orelse .any;
    }
    if (layout.rest) |vi| {
        // Parser always attaches an annotation (defaulting unannotated `rest...` to `any`).
        declared_variadic = try self.typeOf(function.params[vi].annotation.?);
    }

    const params = try syntax.create(TemplateParams);
    if (script_use) |use| try visibility.check(self, use);
    params.* = .{
        .script_use = script_use,
        .availability = inference.availability.asSignature(),
        .layout = layout,
        .names = names,
        .declared_kinds = declared_kinds,
        .declared_variadic = declared_variadic,
        .bind_params = .{
            .names = names,
            .kinds = param_kinds,
            .positional_count = layout.positional,
            .variadic = declared_variadic,
        },
    };
    template.parameters = params;
    return params;
}

const BoundTemplateArgs = struct {
    binding: arguments.Binding(Type),
    slots: std.ArrayList(u32),
    inputs: Context.Window,
    pos_seen: usize,
    bound_named: std.ArrayList([]const u8),
};

fn bindTemplateArgs(
    self: *Compiler,
    context: *Context,
    info: *const TemplateParams,
    args: []const *ast.Expr,
    labels: []const ?[]const u8,
    callee_name: []const u8,
) anyerror!BoundTemplateArgs {
    const scratch = context.localAllocator();
    var binding = try arguments.Binding(Type).init(scratch, info.bind_params, &.{}, args.len, labels);
    var slots: std.ArrayList(u32) = .empty;
    var bound_named: std.ArrayList([]const u8) = .empty;
    var pos_seen: usize = 0;
    var inputs = context.window();

    for (args, 0..) |argument, i| {
        const label = if (labels.len == 0) null else labels[i];
        const destination = binding.supply(label, .any) catch |err|
            return calls.supplyError(self, err, label, callee_name, argument.span);
        if (label) |l| try bound_named.append(scratch, l) else pos_seen += 1;
        const expected: ?Type = if (destination < info.layout.fixed()) info.declared_kinds[destination] else info.declared_variadic;
        const actual = try expressions.compileExpressionWithExpected(self, context, argument, expected);
        if (expected) |exp| try self.require(exp, actual.kind, argument.span);
        inputs.append(actual);
        binding.slots[destination] = .{ .supplied = actual.kind };
        try slots.append(scratch, try self.narrow(destination, argument.span));
    }
    return .{ .binding = binding, .slots = slots, .inputs = inputs, .pos_seen = pos_seen, .bound_named = bound_named };
}

/// Compile a direct call to a polymorphic template function.
pub fn compileTemplateCall(
    self: *Compiler,
    context: *Context,
    template_id: u32,
    call: @FieldType(@FieldType(ast.Expr, "value"), "call"),
    skip: usize,
    span: Span,
) anyerror!Context.Ref {
    const template = &self.build.templates.items[template_id];
    const function = template.statement.value.function;
    const syntax = self.build.syntax_allocator;
    const info = try prepareTemplateParams(self, template, span);
    const args = call.args[skip..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[skip..];
    var bound = try bindTemplateArgs(self, context, info, args, labels, call.name);

    const slot_types = try syntax.alloc(Type, function.params.len);
    for (0..info.layout.fixed()) |slot| {
        if (bound.binding.slots[slot].value()) |supplied_type| {
            slot_types[slot] = info.declared_kinds[slot] orelse supplied_type;
        } else {
            const param = info.layout.at(slot);
            if (param.default == null) {
                if (slot >= info.layout.positional)
                    return self.fail(span, "missing required named argument '{s}' for '{s}'", .{ info.names[slot], call.name })
                else
                    return self.fail(span, "missing argument '{s}' for '{s}'", .{ info.names[slot], call.name });
            }
            if (info.declared_kinds[slot]) |exp| {
                slot_types[slot] = exp;
            } else {
                slot_types[slot] = (try defaults.resolve(self, template, span))[slot].?.kind;
            }
        }
    }
    if (info.declared_variadic) |v| slot_types[info.layout.fixed()] = v;

    const instantiated = try specialize.instantiate(self, template_id, slot_types, span);
    const callee = instantiated.descriptor;
    const callee_params = arguments.Parameters.bytecode(callee);
    const inputs = try calls.emitMissingAndPermute(self, context, Type, bound.binding.slots[0..info.layout.fixed()], &bound.slots, bound.inputs, callee_params, .{ .specialization = instantiated }, call.name, span);
    const index = try context.immediate(context.code.len, .{ .call = instantiated }, span);
    return context.define(.{ .op = .call, .a = index, .b = inputs.len }, inputs, callee.result, span);
}

/// Resolve `expr` if it directly names a polymorphic template function
/// (emitting any required cross-module initialization check).
pub fn resolveTemplateReceiver(self: *Compiler, context: *Context, expr_: *ast.Expr) !?u32 {
    const expr = ungroup(expr_);
    switch (expr.value) {
        .name => |name| {
            if (context.lookup(name, expr.span) != null) return null;
            const resolved = self.environment.unit.resolverAt(expr.span.start).callable(self.environment.unit.scopeAt(expr.span.start), name);
            if (resolved.shadowed) return null;
            const target = modules.callTarget(self, name, resolved.member) orelse return null;
            if (target != .template) return null;
            if (resolved.member) |member| if (member.module != self.environment.module_index)
                try context.checkImport(member.module, member.initializer, expr.span);
            return target.template;
        },
        .member => |member| {
            const module_index = modules.moduleExpression(self, member.object) orelse return null;
            const exposed = try modules.importedExport(self, module_index, member.name, expr.span);
            if (exposed.target != .template) return null;
            try context.checkImport(module_index, modules.moduleInitializer(self, member.object), expr.span);
            return exposed.target.template;
        },
        else => return null,
    }
}

/// Partially apply a polymorphic template via `template.with(...)` when every
/// unannotated parameter is bound by `.with`.
pub fn compileTemplateWith(
    self: *Compiler,
    context: *Context,
    template_id: u32,
    call: @FieldType(@FieldType(ast.Expr, "value"), "call"),
    span: Span,
) anyerror!Context.Ref {
    const template = &self.build.templates.items[template_id];
    const function = template.statement.value.function;
    const syntax = self.build.syntax_allocator;
    const info = try prepareTemplateParams(self, template, span);
    const args = call.args[1..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[1..];

    // Reserve the callee's evaluation point before its arguments.
    const callee = try context.read(.constant, 0, .function, call.args[0].span);
    const bound = try bindTemplateArgs(self, context, info, args, labels, function.name);

    const slot_types = try syntax.alloc(Type, function.params.len);
    for (0..info.layout.fixed()) |slot| {
        if (bound.binding.slots[slot].value()) |supplied| {
            slot_types[slot] = info.declared_kinds[slot] orelse supplied;
        } else if (info.declared_kinds[slot]) |declared| {
            slot_types[slot] = declared;
        } else {
            return self.fail(span, "cannot partially apply polymorphic function '{s}': unannotated parameter '{s}' must be bound in '.with'", .{ function.name, info.names[slot] });
        }
    }
    if (info.declared_variadic) |v| slot_types[info.layout.fixed()] = v;

    const instantiated = try specialize.instantiate(self, template_id, slot_types, span);
    if (callee.origin) |site| {
        const fn_const = try context.immediate(site.constant, .{ .function = instantiated }, call.args[0].span);
        context.code.items(.instruction)[site.constant].a = fn_const;
    }

    const names = try context.callNames(call.argument_names, 1, span);
    const bound_function = try context.fixed(.{ .op = .bind_function, .a = names, .b = bound.inputs.len }, callee.withArguments(bound.inputs), span);
    const concrete_sig = try function_types.fromBytecode(syntax, instantiated.descriptor);
    const remaining = try function_types.partialApply(syntax, concrete_sig, bound.pos_seen, bound.bound_named.items);
    return bound_function.as(.functionSignature(try self.internFunctionType(remaining)));
}

/// Instantiate a polymorphic template to satisfy a target `fn(...) -> R` type.
pub fn instantiateForExpected(
    self: *Compiler,
    context: *Context,
    template_id: u32,
    expected_sig_id: u32,
    span: Span,
) anyerror!Context.Ref {
    const template = &self.build.templates.items[template_id];
    const function = template.statement.value.function;
    const expected_sig = self.build.function_types.items[expected_sig_id];
    const syntax = self.build.syntax_allocator;
    const info = try prepareTemplateParams(self, template, span);

    if (info.layout.requiredPositionalCount() > expected_sig.requiredPositionalCount() or
        (info.declared_variadic == null and expected_sig.positional_count > info.layout.positional) or
        (expected_sig.variadic != null and info.declared_variadic == null))
    {
        return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
    }

    const slot_types = try syntax.alloc(Type, function.params.len);
    for (0..info.layout.fixed()) |slot| {
        const param = info.layout.at(slot);
        const declared = info.declared_kinds[slot];
        if (slot < info.layout.positional) {
            if (slot < expected_sig.positional_count) {
                const exp_param = expected_sig.params[slot].kind;
                if (declared) |d| {
                    if (!function_types.acceptsType(self.build.function_types.items, d, exp_param, true))
                        return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
                    slot_types[slot] = d;
                } else {
                    slot_types[slot] = exp_param;
                }
            } else {
                if (param.default == null) return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
                slot_types[slot] = declared orelse (try defaults.resolve(self, template, span))[slot].?.kind;
            }
        } else {
            if (expected_sig.findNamed(param.name)) |exp_named| {
                if (exp_named.optional and param.default == null)
                    return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
                if (declared) |d| {
                    if (!function_types.acceptsType(self.build.function_types.items, d, exp_named.kind, true))
                        return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
                    slot_types[slot] = d;
                } else {
                    slot_types[slot] = exp_named.kind;
                }
            } else {
                if (param.default == null) return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
                slot_types[slot] = declared orelse (try defaults.resolve(self, template, span))[slot].?.kind;
            }
        }
    }
    if (info.declared_variadic) |v| slot_types[info.layout.fixed()] = v;

    const instantiated = try specialize.instantiate(self, template_id, slot_types, span);
    const concrete_sig = try function_types.fromBytecode(syntax, instantiated.descriptor);
    const concrete_type = Type.functionSignature(try self.internFunctionType(concrete_sig));
    try self.require(Type.functionSignature(expected_sig_id), concrete_type, span);
    const index = try context.immediate(context.code.len, .{ .function = instantiated }, span);
    const callee = try context.read(.constant, index, .function, span);
    return callee.as(concrete_type);
}
