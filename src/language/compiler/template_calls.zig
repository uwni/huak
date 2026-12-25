//! Call-site monomorphization calls: invoking polymorphic templates,
//! target-typed instantiation, `.with(...)` partial application on templates,
//! and mixfix arity checking.
const std = @import("std");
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
const ungroup = ast.ungroup;

/// Compile a direct call to a polymorphic template function.
pub fn compileTemplateCall(
    self: *Compiler,
    context: *Context,
    template_id: u32,
    call: @FieldType(@FieldType(ast.Expr, "value"), "call"),
    skip: usize,
    span: Span,
) anyerror!Type {
    const template = self.build.templates.items[template_id];
    const function = template.statement.value.function;
    const syntax = self.build.syntax_allocator;
    const args = call.args[skip..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[skip..];

    const pos_count = ast.positionalCount(function.params);
    const variadic_idx = ast.variadicIndex(function.params);
    const fixed = function.params.len - @intFromBool(variadic_idx != null);

    const names = try syntax.alloc([]const u8, fixed);
    const declared_kinds = try syntax.alloc(?Type, fixed);
    const param_kinds_for_binding = try syntax.alloc(Type, fixed);
    var declared_variadic: ?Type = null;
    {
        const saved_env = self.environment;
        self.environment = self.build.environments[template.module];
        defer self.environment = saved_env;
        for (0..fixed) |slot| {
            const param = ast.parameterAtSlot(function.params, slot);
            names[slot] = param.name;
            declared_kinds[slot] = if (param.annotation) |ann| try self.typeOf(ann) else null;
            param_kinds_for_binding[slot] = declared_kinds[slot] orelse .any;
        }
        if (variadic_idx) |vi| {
            const vp = function.params[vi];
            declared_variadic = if (vp.annotation) |ann| try self.typeOf(ann) else null;
        }
    }

    const bind_params: arguments.Parameters = .{
        .names = names,
        .kinds = param_kinds_for_binding,
        .positional_count = pos_count,
        .variadic = if (variadic_idx != null) (declared_variadic orelse .any) else null,
    };
    var binding = try arguments.Binding(Type).init(syntax, bind_params, &.{}, args.len, labels);
    var slots: std.ArrayList(u32) = .empty;
    var variadic_joined: ?Type = null;

    for (args, 0..) |argument, source_index| {
        const label = if (labels.len == 0) null else labels[source_index];
        const destination = binding.supply(label, .any) catch |err| switch (err) {
            error.PositionalOnlyArgument => return self.fail(argument.span, "parameter '{s}' of '{s}' is positional-only and cannot be passed by name", .{ label.?, call.name }),
            error.UnknownArgument => return self.fail(argument.span, "unknown argument '{s}' for '{s}'", .{ label.?, call.name }),
            error.TooManyArguments => return self.fail(argument.span, "too many positional arguments for '{s}'", .{call.name}),
            error.DuplicateArgument => return self.fail(argument.span, "argument '{s}' supplied more than once", .{label.?}),
        };
        const expected: ?Type = if (destination < fixed) declared_kinds[destination] else declared_variadic;
        const actual = try expressions.compileExpressionWithExpected(self, context, argument, expected);
        if (expected) |exp| try self.require(exp, actual, argument.span);
        binding.slots[destination] = .{ .supplied = actual };
        if (destination >= fixed) {
            variadic_joined = if (variadic_joined) |prev| Type.join(prev, actual) else actual;
        }
        try slots.append(syntax, try self.narrow(destination, argument.span));
    }

    const slot_types = try syntax.alloc(Type, function.params.len);
    for (0..fixed) |slot| {
        if (binding.slots[slot].value()) |supplied_type| {
            slot_types[slot] = declared_kinds[slot] orelse supplied_type;
        } else {
            const param = ast.parameterAtSlot(function.params, slot);
            const default_expr = param.default orelse {
                if (slot >= pos_count)
                    return self.fail(span, "missing required named argument '{s}' for '{s}'", .{ names[slot], call.name })
                else
                    return self.fail(span, "missing argument '{s}' for '{s}'", .{ names[slot], call.name });
            };
            if (declared_kinds[slot]) |exp| {
                slot_types[slot] = exp;
            } else {
                const saved_env = self.environment;
                self.environment = self.build.environments[template.module];
                defer self.environment = saved_env;
                slot_types[slot] = try specialize.evalTypeOf(self, null, default_expr);
            }
        }
    }
    if (variadic_idx != null) {
        slot_types[fixed] = declared_variadic orelse (variadic_joined orelse .any);
    }

    const instantiated = try specialize.instantiate(self, template_id, slot_types, span);
    const callee = calls.callFunction(self, instantiated.function);
    const callee_params = arguments.Parameters.bytecode(callee);

    for (0..fixed) |slot| {
        if (binding.slots[slot] != .empty) continue;
        switch (callee_params.missing(slot)) {
            .call => |def_callee| _ = try context.emit(.call, def_callee, 0, span),
            .constant => |val| try context.constant(val, span),
            .omitted => try context.constant(.omitted, span),
            .required => unreachable,
        }
        try slots.append(syntax, @intCast(slot));
    }

    var ordered = true;
    for (slots.items, 0..) |slot, index| if (slot != index) {
        ordered = false;
        break;
    };
    if (!ordered) {
        const bind_index = try self.narrow(self.build.argument_bindings.items.len, span);
        const count = try self.narrow(slots.items.len, span);
        try self.build.argument_bindings.append(self.allocator, .{ .slots = try self.allocator.dupe(u32, slots.items), .parameter_count = count });
        _ = try context.emit(.bind_arguments, bind_index, count, span);
    }
    _ = try context.emit(.call, instantiated.function, try self.narrow(slots.items.len, span), span);
    return instantiated.result;
}

/// Resolve `expr` if it directly names a polymorphic template function
/// (emitting any required cross-module initialization check).
pub fn resolveTemplateReceiver(self: *Compiler, context: *Context, expr_: *ast.Expr) !?u32 {
    const expr = ungroup(expr_);
    switch (expr.value) {
        .name => |name| {
            if (context.resolve(name, expr.span) != null) return null;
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
/// unannotated parameter is bound by `.with` (or has a default).
pub fn compileTemplateWith(
    self: *Compiler,
    context: *Context,
    template_id: u32,
    call: @FieldType(@FieldType(ast.Expr, "value"), "call"),
    span: Span,
) anyerror!Type {
    const template = self.build.templates.items[template_id];
    const function = template.statement.value.function;
    const syntax = self.build.syntax_allocator;
    const args = call.args[1..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[1..];

    const pos_count = ast.positionalCount(function.params);
    const variadic_idx = ast.variadicIndex(function.params);
    const fixed = function.params.len - @intFromBool(variadic_idx != null);

    const names = try syntax.alloc([]const u8, fixed);
    const declared_kinds = try syntax.alloc(?Type, fixed);
    const param_kinds = try syntax.alloc(Type, fixed);
    var declared_variadic: ?Type = null;
    {
        const saved_env = self.environment;
        self.environment = self.build.environments[template.module];
        defer self.environment = saved_env;
        for (0..fixed) |slot| {
            const param = ast.parameterAtSlot(function.params, slot);
            names[slot] = param.name;
            declared_kinds[slot] = if (param.annotation) |ann| try self.typeOf(ann) else null;
            param_kinds[slot] = declared_kinds[slot] orelse .any;
        }
        if (variadic_idx) |vi| {
            declared_variadic = if (function.params[vi].annotation) |ann| try self.typeOf(ann) else null;
        }
    }

    // Reserve callee slot below arguments; patch its constant once instantiated.
    const callee_inst = try context.emit(.constant, 0, 0, call.args[0].span);

    const bind_params: arguments.Parameters = .{
        .names = names,
        .kinds = param_kinds,
        .positional_count = pos_count,
        .variadic = if (variadic_idx != null) (declared_variadic orelse .any) else null,
    };
    var binding = try arguments.Binding(Type).init(syntax, bind_params, &.{}, args.len, labels);
    var pos_seen: usize = 0;
    var bound_named: std.ArrayList([]const u8) = .empty;
    var variadic_joined: ?Type = null;

    for (args, 0..) |argument, i| {
        const label = if (labels.len == 0) null else labels[i];
        const destination = binding.supply(label, .any) catch |err| switch (err) {
            error.PositionalOnlyArgument => return self.fail(argument.span, "parameter '{s}' of '{s}' is positional-only and cannot be passed by name", .{ label.?, function.name }),
            error.UnknownArgument => return self.fail(argument.span, "unknown named argument '{s}' for '.with'", .{label.?}),
            error.TooManyArguments => return self.fail(argument.span, "too many positional arguments for '.with'", .{}),
            error.DuplicateArgument => return self.fail(argument.span, "argument '{s}' supplied more than once", .{label.?}),
        };
        if (label) |l| try bound_named.append(syntax, l) else pos_seen += 1;
        const expected: ?Type = if (destination < fixed) declared_kinds[destination] else declared_variadic;
        const actual = try expressions.compileExpressionWithExpected(self, context, argument, expected);
        if (expected) |exp| try self.require(exp, actual, argument.span);
        binding.slots[destination] = .{ .supplied = actual };
        if (destination >= fixed) {
            variadic_joined = if (variadic_joined) |prev| Type.join(prev, actual) else actual;
        }
    }

    const slot_types = try syntax.alloc(Type, function.params.len);
    for (0..fixed) |slot| {
        if (binding.slots[slot].value()) |supplied| {
            slot_types[slot] = declared_kinds[slot] orelse supplied;
        } else if (declared_kinds[slot]) |declared| {
            slot_types[slot] = declared;
        } else {
            return self.fail(span, "cannot partially apply polymorphic function '{s}': unannotated parameter '{s}' must be bound in '.with'", .{ function.name, names[slot] });
        }
    }
    if (variadic_idx != null) {
        slot_types[fixed] = declared_variadic orelse (variadic_joined orelse .any);
    }

    const instantiated = try specialize.instantiate(self, template_id, slot_types, span);
    const fn_const = try self.addConstant(.{ .function = .{ .bytecode = instantiated.function } }, call.args[0].span);
    context.code.items(.instruction)[callee_inst].a = fn_const;

    _ = try context.emit(.bind_function, try calls.callNames(self, call.argument_names, 1, span), try self.narrow(args.len, span), span);
    const concrete_sig = try function_types.fromBytecode(syntax, calls.callFunction(self, instantiated.function));
    const remaining = try function_types.partialApply(syntax, concrete_sig, pos_seen, bound_named.items);
    return Type.functionSignature(try self.internFunctionType(remaining));
}

/// Instantiate a polymorphic template to satisfy a target `fn(...) -> R` type.
pub fn instantiateForExpected(
    self: *Compiler,
    context: *Context,
    template_id: u32,
    expected_sig_id: u32,
    span: Span,
) anyerror!Type {
    const template = self.build.templates.items[template_id];
    const function = template.statement.value.function;
    const expected_sig = self.build.function_types.items[expected_sig_id];
    const syntax = self.build.syntax_allocator;

    const pos_count = ast.positionalCount(function.params);
    const variadic_idx = ast.variadicIndex(function.params);
    const fixed = function.params.len - @intFromBool(variadic_idx != null);

    var req_pos = pos_count;
    while (req_pos != 0 and ast.parameterAtSlot(function.params, req_pos - 1).default != null) req_pos -= 1;
    if (req_pos > expected_sig.requiredPositionalCount() or (variadic_idx == null and expected_sig.positional_count > pos_count))
        return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
    if (expected_sig.variadic != null and variadic_idx == null)
        return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });

    const slot_types = try syntax.alloc(Type, function.params.len);
    const saved_env = self.environment;
    self.environment = self.build.environments[template.module];
    defer self.environment = saved_env;

    for (0..fixed) |slot| {
        const param = ast.parameterAtSlot(function.params, slot);
        const declared: ?Type = if (param.annotation) |ann| try self.typeOf(ann) else null;
        if (slot < pos_count) {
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
                const def_expr = param.default orelse return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
                slot_types[slot] = declared orelse try specialize.evalTypeOf(self, null, def_expr);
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
                const def_expr = param.default orelse return self.fail(span, "polymorphic function '{s}' does not match expected type {f}", .{ function.name, self.fmtType(Type.functionSignature(expected_sig_id)) });
                slot_types[slot] = declared orelse try specialize.evalTypeOf(self, null, def_expr);
            }
        }
    }
    if (variadic_idx) |vi| {
        const vp = function.params[vi];
        const declared: ?Type = if (vp.annotation) |ann| try self.typeOf(ann) else null;
        slot_types[fixed] = declared orelse (expected_sig.variadic orelse .any);
    }

    self.environment = saved_env;
    const instantiated = try specialize.instantiate(self, template_id, slot_types, span);
    const concrete = calls.callFunction(self, instantiated.function);
    const concrete_sig = try function_types.fromBytecode(syntax, concrete);
    const concrete_id = try self.internFunctionType(concrete_sig);
    const concrete_type = Type.functionSignature(concrete_id);
    try self.require(Type.functionSignature(expected_sig_id), concrete_type, span);
    try context.constant(.{ .function = .{ .bytecode = instantiated.function } }, span);
    return concrete_type;
}

/// Check whether a template's AST parameters satisfy a mixfix arity.
pub fn checkMixfixTemplate(self: *Compiler, template_id: u32, name: []const u8, arity: usize, span: Span) !void {
    const function = self.build.templates.items[template_id].statement.value.function;
    const pos_count = ast.positionalCount(function.params);
    const variadic = ast.variadicIndex(function.params) != null;
    for (function.params) |param| if (param.named and param.default == null)
        return self.fail(span, "mixfix function '{s}' has required named parameter '{s}'", .{ name, param.name });
    var min_pos = pos_count;
    while (min_pos != 0 and ast.parameterAtSlot(function.params, min_pos - 1).default != null) min_pos -= 1;
    const ok = arity >= min_pos and (if (variadic) true else arity <= pos_count);
    if (!ok) return self.fail(span, "mixfix function '{s}' does not accept {d} arguments", .{ name, arity });
}
