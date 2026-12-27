//! Calls: finding a call's callee, binding arguments, and emitting missing defaults.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const arguments = @import("../arguments.zig");
const Type = bc.Type;
const Span = source.Span;
const expressions = @import("expressions.zig");
const inference = @import("inference.zig");
const modules = @import("modules.zig");
const lowering = @import("lowering.zig");
const template_calls = @import("template_calls.zig");
const function_values = @import("function_values.zig");
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const CallableTarget = modules.CallableTarget;
const CallTarget = modules.CallTarget;
const ungroup = ast.ungroup;

fn compileResolvedCall(self: *Compiler, context: *Context, imported_symbol: CallableTarget, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, span: Span) anyerror!Context.Ref {
    const target = imported_symbol.target;
    if (target == .global) {
        const kind = self.build.types.items[target.global];
        if (!kind.isCallable() and !kind.is(.any)) return self.fail(span, "export '{s}' is not callable", .{call.name});
        if (imported_symbol.module) |module| try context.checkImport(module, imported_symbol.initializer, span);
        const callee = try context.read(.global, target.global, kind, span);
        return function_values.callFunctionValue(self, context, callee, call, skip, span);
    }
    if (target != .function and target != .template and target != .builtin and target != .record) return self.fail(span, "export '{s}' is not a function or struct", .{call.name});
    if (imported_symbol.module) |module| try context.checkImport(module, imported_symbol.initializer, span);
    return compileCall(self, context, target, call, skip, span);
}

pub fn callFunction(self: *const Compiler, index: u32) bc.Function {
    return if (index < self.function_base) self.build.functions.items[index] else self.output.items[index - self.function_base];
}

pub fn callNames(self: *Compiler, context: *const Context, names: []const ?[]const u8, skip: usize, span: Span) !u32 {
    if (names.len == 0 or context.type_only) return 0;
    try self.build.argument_names.append(self.allocator, try self.allocator.dupe(?[]const u8, names[skip..]));
    return self.narrow(self.build.argument_names.items.len, span);
}

pub fn appendArgumentBinding(self: *Compiler, context: *const Context, slots: []const u32, span: Span) !u32 {
    if (context.type_only) return 0;
    const index = try self.narrow(self.build.argument_bindings.items.len, span);
    const count = try self.narrow(slots.len, span);
    try self.build.argument_bindings.append(self.allocator, .{ .slots = try self.allocator.dupe(u32, slots), .parameter_count = count });
    return index;
}

const SupplyError = error{ PositionalOnlyArgument, UnknownArgument, TooManyArguments, DuplicateArgument };

pub fn supplyError(
    self: *Compiler,
    err: SupplyError,
    label: ?[]const u8,
    callee_name: []const u8,
    span: Span,
) error{LanguageError} {
    return switch (err) {
        error.PositionalOnlyArgument => self.fail(span, "parameter '{s}' of '{s}' is positional-only and cannot be passed by name", .{ label.?, callee_name }),
        error.UnknownArgument => self.fail(span, "unknown argument '{s}' for '{s}'", .{ label.?, callee_name }),
        error.TooManyArguments => self.fail(span, "too many positional arguments for '{s}'", .{callee_name}),
        error.DuplicateArgument => self.fail(span, "argument '{s}' supplied more than once", .{label.?}),
    };
}

/// Extend the supplied window with defaults and permute to parameter order.
pub fn emitMissingAndPermute(
    self: *Compiler,
    context: *Context,
    comptime T: type,
    binding_slots: []const arguments.Binding(T).Slot,
    slots: *std.ArrayList(u32),
    supplied: Context.Window,
    parameters: arguments.Parameters,
    callee_name: []const u8,
    span: Span,
) !Context.Window {
    var inputs = supplied;
    for (binding_slots, 0..) |slot, index| {
        if (slot != .empty) continue;
        const value = switch (parameters.missing(index)) {
            .call => |callee| try context.define(.{ .op = .call, .a = callee }, context.window(), parameters.kind(index), span),
            .constant => |default| try context.constant(default, span),
            .omitted => try context.constant(.omitted, span),
            .required => if (index >= parameters.positional_count)
                return self.fail(span, "missing required named argument '{s}' for '{s}'", .{ parameters.names[index], callee_name })
            else
                return self.fail(span, "missing argument '{s}' for '{s}'", .{ parameters.names[index], callee_name }),
        };
        inputs.append(value);
        try slots.append(self.build.syntax_allocator, @intCast(index));
    }
    std.debug.assert(inputs.len == slots.items.len);
    for (slots.items, 0..) |slot, index| if (slot != index) {
        const binding = try appendArgumentBinding(self, context, slots.items, span);
        return (try context.emit(.{ .op = .bind_arguments, .a = binding, .b = inputs.len }, inputs, span)).values;
    };
    return inputs;
}

fn compileCall(self: *Compiler, context: *Context, target: CallTarget, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, span: Span) anyerror!Context.Ref {
    switch (target) {
        .template => |template_id| return template_calls.compileTemplateCall(self, context, template_id, call, skip, span),
        inline .function, .builtin => |index, kind| {
            if (kind == .function and index >= self.function_base)
                try lowering.ensureConcreteFunctionCompiled(self, index - self.function_base, span);
            const callee = if (kind == .function) callFunction(self, index) else builtin.signature(index);
            const params = if (kind == .function) arguments.Parameters.bytecode(callee) else arguments.Parameters.native(callee);
            const args = call.args[skip..];
            const needs_binding = call.argument_names.len != 0 or (kind == .function and callee.hasNamedParameters() and callee.variadic != null);
            const inputs = if (needs_binding)
                try compileBoundArguments(self, context, call, skip, params, span)
            else positional: {
                const minimum = if (kind == .function) callee.requiredPositionalCount() else callee.minimum;
                const values = try compileArguments(self, context, call.name, args, params.kinds[0..params.positional_count], minimum, params.variadic, span);
                if (kind == .function) if (callee.requiredNamedParameter()) |missing|
                    return self.fail(span, "missing required named argument '{s}' for '{s}'", .{ missing, call.name });
                break :positional values;
            };
            const ins: bc.Instruction = .{
                .op = if (kind == .function) .call else .call_builtin,
                .a = if (kind == .function) index else @backingInt(index),
                .b = inputs.len,
            };
            const result = if (kind == .builtin) inference.builtinResult(self, context, callee, args) else callee.result;
            return context.define(ins, inputs, result, span);
        },
        .record => |index| return compileRecordCall(self, context, index, call, skip, span),
        else => unreachable,
    }
}

fn compileRecordCall(self: *Compiler, context: *Context, index: u32, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, span: Span) anyerror!Context.Ref {
    const record = self.build.records.items[index];
    const syntax = self.build.syntax_allocator;
    const names = try syntax.alloc([]const u8, record.fields.len);
    const kinds = try syntax.alloc(Type, record.fields.len);
    const defaults = try syntax.alloc(?u32, record.fields.len);
    for (record.fields, names, kinds, defaults) |field, *name, *kind, *default| {
        name.* = field.name;
        kind.* = field.kind;
        default.* = field.default_function;
    }
    const inputs = try compileBoundArguments(self, context, call, skip, .{
        .names = names,
        .kinds = kinds,
        .positional_count = record.positional_count,
        .default_functions = defaults,
    }, span);
    return context.define(.{ .op = .make_record, .a = index, .b = inputs.len }, inputs, .record(index), span);
}

fn compileBoundArguments(self: *Compiler, context: *Context, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, parameters: arguments.Parameters, span: Span) anyerror!Context.Window {
    const args = call.args[skip..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[skip..];
    var order = try ArgumentOrder.init(self, parameters, args, labels);
    return order.compile(self, context, call.name, args, span);
}

/// Resolve supplied slots once, before an expansion decides which defaults
/// need program storage. Report a bad label only after evaluating its prefix.
pub const ArgumentOrder = struct {
    binding: arguments.Binding(void),
    slots: std.ArrayList(u32) = .empty,
    failure: ?struct { err: SupplyError, label: ?[]const u8 } = null,

    pub fn init(compiler: *Compiler, parameters: arguments.Parameters, args: []const *ast.Expr, labels: []const ?[]const u8) !ArgumentOrder {
        const syntax = compiler.build.syntax_allocator;
        var order: ArgumentOrder = .{ .binding = try .init(syntax, parameters, &.{}, args.len, labels) };
        for (args, 0..) |argument, i| {
            const label = if (labels.len == 0) null else labels[i];
            const slot = order.binding.supply(label, {}) catch |err| {
                order.failure = .{ .err = err, .label = label };
                break;
            };
            try order.slots.append(syntax, try compiler.narrow(slot, argument.span));
        }
        return order;
    }

    pub fn compile(order: *ArgumentOrder, compiler: *Compiler, context: *Context, name: []const u8, args: []const *ast.Expr, span: Span) anyerror!Context.Window {
        const binding = order.binding;
        var inputs = context.window();
        for (args[0..order.slots.items.len], order.slots.items) |argument, slot| {
            const expected = binding.params.kind(slot);
            const value = try expressions.compileExpressionWithExpected(compiler, context, argument, expected);
            try compiler.require(expected, value.kind, argument.span);
            inputs.append(value);
        }
        if (order.failure) |bad| return supplyError(compiler, bad.err, bad.label, name, args[order.slots.items.len].span);
        return emitMissingAndPermute(compiler, context, void, binding.slots[0..binding.count], &order.slots, inputs, binding.params, name, span);
    }
};

fn compileArguments(self: *Compiler, context: *Context, name: []const u8, args: []const *ast.Expr, fixed: []const Type, minimum: usize, variadic: ?Type, span: Span) anyerror!Context.Window {
    const count = args.len;
    if (count < minimum or (variadic == null and count > fixed.len)) {
        if (variadic != null) return self.fail(span, "function '{s}' expects at least {d} arguments, found {d}", .{ name, minimum, count });
        if (minimum == fixed.len) return self.fail(span, "function '{s}' expects {d} arguments, found {d}", .{ name, minimum, count });
        return self.fail(span, "function '{s}' expects {d}..{d} arguments, found {d}", .{ name, minimum, fixed.len, count });
    }
    var inputs = context.window();
    for (args, 0..) |argument, i| {
        const kind = bc.types.ParameterSlot.resolve(fixed, variadic, null, i).?.kind;
        const value = try expressions.compileExpressionWithExpected(self, context, argument, kind);
        try self.require(kind, value.kind, argument.span);
        inputs.append(value);
    }
    return inputs;
}

/// A call: partial application, native namespaces, module members, bindings and declared functions.
pub fn compileCallExpression(self: *Compiler, context: *Context, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), span: Span) anyerror!Context.Ref {
    if (call.qualified) |name| return compileResolvedCall(self, context, try modules.qualifiedTarget(self, name.*), call, 0, span);
    if (call.dot and std.mem.eql(u8, call.name, "with")) return function_values.compileWithCall(self, context, call, span);
    if (call.dot and call.args.len != 0 and ungroup(call.args[0]).value == .name) {
        if (modules.defaultNamespace(self, context, ungroup(call.args[0]).value.name, span)) |native| {
            const signature = builtin.namespaceLookup(native, call.name) orelse return self.fail(span, "{s} has no function '{s}'", .{ native.name(), call.name });
            return compileCall(self, context, .{ .builtin = signature.id }, call, 1, span);
        }
    }
    if (call.dot and call.args.len != 0) if (modules.moduleExpression(self, call.args[0])) |module_index| {
        const exposed = try modules.importedExport(self, module_index, call.name, span);
        return compileResolvedCall(self, context, .{ .module = module_index, .initializer = modules.moduleInitializer(self, call.args[0]), .target = exposed.target }, call, 1, span);
    };
    const scoped_call = self.environment.unit.resolverAt(span.start).callable(self.environment.unit.scopeAt(span.start), call.name);
    if (context.resolve(call.name, span)) |binding| {
        const kind = context.type_env.typeOf(binding);
        if (!kind.isCallable() and !kind.is(.any)) return self.fail(span, "binding '{s}' is not callable", .{call.name});
        const callee = try context.load(binding, span);
        return function_values.callFunctionValue(self, context, callee, call, 0, span);
    }
    if (scoped_call.shadowed) return self.fail(span, "binding '{s}' is not callable", .{call.name});
    const target = (if (scoped_call.namespace) |owner| modules.namespaceCallTarget(self, owner, call.name) else modules.callTarget(self, call.name, scoped_call.member)) orelse {
        if (scoped_call.namespace != null) return self.fail(span, "module namespace '{s}' is not callable", .{call.name});
        if (scoped_call.member != null) return self.fail(span, "struct declarations must be at script top level", .{});
        return self.fail(span, "unknown function '{s}'; import its module before calling it", .{call.name});
    };
    if (scoped_call.namespace) |module_index| {
        try context.checkImport(module_index, scoped_call.namespace_initializer, span);
    } else if (scoped_call.member) |member| if (member.module != self.environment.module_index) {
        return compileResolvedCall(self, context, .{ .module = member.module, .initializer = member.initializer, .target = target }, call, 0, span);
    };
    return compileCall(self, context, target, call, 0, span);
}
