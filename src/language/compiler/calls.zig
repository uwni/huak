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
const declarations = @import("declarations.zig");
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

/// A declaration owns its literals for the lifetime of the program. An
/// expansion creates literals in the caller. A template retains its defaults
/// when the selected specialization is first published.
const Defaults = union(enum) {
    declaration,
    expansion,
    specialization: *@import("specialize.zig").Specialization,
};

/// Extend the supplied window with defaults and permute to parameter order.
pub fn emitMissingAndPermute(
    self: *Compiler,
    context: *Context,
    comptime T: type,
    binding_slots: []const arguments.Binding(T).Slot,
    slots: *std.ArrayList(u32),
    supplied: Context.Window,
    parameters: arguments.Parameters,
    defaults: Defaults,
    callee_name: []const u8,
    span: Span,
) !Context.Window {
    var inputs = supplied;
    for (binding_slots, 0..) |slot, index| {
        if (slot != .empty) continue;
        const value = switch (parameters.missing(index)) {
            .call => |callee| blk: {
                const target = switch (defaults) {
                    .specialization => |instance| try context.immediate(context.code.len, .{ .default = .{ .callee = instance, .slot = callee } }, span),
                    .declaration => callee,
                    .expansion => unreachable,
                };
                break :blk try context.define(.{ .op = .call, .a = target }, context.window(), parameters.kind(index), span);
            },
            .constant => |default| blk: {
                const k = switch (defaults) {
                    .declaration => try context.immediate(context.code.len, .{ .constant = default }, span),
                    .expansion => try context.addConstant(default, span),
                    .specialization => |instance| try context.immediate(context.code.len, .{ .default = .{ .callee = instance, .slot = try self.narrow(index, span) } }, span),
                };
                break :blk try context.read(.constant, k, default.valueType(), span);
            },
            .omitted => try context.constant(.omitted, span),
            .required => if (index >= parameters.positional_count)
                return self.fail(span, "missing required named argument '{s}' for '{s}'", .{ parameters.names[index], callee_name })
            else
                return self.fail(span, "missing argument '{s}' for '{s}'", .{ parameters.names[index], callee_name }),
        };
        inputs.append(value);
        try slots.append(context.localAllocator(), @intCast(index));
    }
    std.debug.assert(inputs.len == slots.items.len);
    for (slots.items, 0..) |slot, index| if (slot != index) {
        const binding = try context.argumentBinding(slots.items, span);
        return (try context.emit(.{ .op = .bind_arguments, .a = binding, .b = inputs.len }, inputs, span)).values;
    };
    return inputs;
}

fn compileCall(self: *Compiler, context: *Context, target: CallTarget, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, span: Span) anyerror!Context.Ref {
    if ((target == .function or target == .template) and context.deferResult()) {
        var inputs = context.window();
        for (call.args[skip..]) |argument| inputs.append(try expressions.compileExpression(self, context, argument));
        return context.define(.{ .op = .call, .b = inputs.len }, inputs, .any, span);
    }
    switch (target) {
        .template => |template_id| return template_calls.compileTemplateCall(self, context, template_id, call, skip, span),
        inline .function, .builtin => |index, kind| {
            const callee = if (kind == .function) try declarations.function(context, index, span) else builtin.signature(index);
            const params = if (kind == .function) arguments.Parameters.bytecode(callee) else arguments.Parameters.native(callee);
            const args = call.args[skip..];
            var result = if (kind == .builtin) inference.Result.init(callee) else {};
            const refinement = if (kind == .builtin) &result else null;
            const needs_binding = call.argument_names.len != 0 or (kind == .function and callee.hasNamedParameters() and callee.variadic != null);
            const inputs = if (needs_binding)
                try compileBoundArguments(context, call, skip, params, refinement, span)
            else positional: {
                const minimum = if (kind == .function) callee.requiredPositionalCount() else callee.minimum;
                const values = try compileArguments(self, context, call.name, args, params.kinds[0..params.positional_count], minimum, params.variadic, refinement, span);
                if (kind == .function) if (callee.requiredNamedParameter()) |missing|
                    return self.fail(span, "missing required named argument '{s}' for '{s}'", .{ missing, call.name });
                break :positional values;
            };
            // Callback effects follow evaluation of every argument. The
            // operand window no longer carries their types after binding.
            if (kind == .builtin and (result.invokes_script or result.guard != null))
                try context.type_env.invalidateUnless(context, if (result.invokes_script) null else result.guard);
            const ins: bc.Instruction = .{
                .op = if (kind == .function) .call else .call_builtin,
                .a = if (kind == .function) index else @backingInt(index),
                .b = inputs.len,
            };
            var value = try context.define(ins, inputs, if (kind == .builtin) result.kind else callee.result, span);
            if (kind == .builtin) value.refinement = result.refinement;
            return value;
        },
        .record => |index| return compileRecordCall(self, context, index, call, skip, span),
        else => unreachable,
    }
}

fn compileRecordCall(self: *Compiler, context: *Context, index: u32, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, span: Span) anyerror!Context.Ref {
    const record = try declarations.record(self, index, span, context.deferResult());
    const scratch = context.localAllocator();
    const names = try scratch.alloc([]const u8, record.fields.len);
    const kinds = try scratch.alloc(Type, record.fields.len);
    const defaults = try scratch.alloc(?u32, record.fields.len);
    for (record.fields, names, kinds, defaults) |field, *name, *kind, *default| {
        name.* = field.name;
        kind.* = field.kind;
        default.* = field.default_function;
    }
    const inputs = try compileBoundArguments(context, call, skip, .{
        .names = names,
        .kinds = kinds,
        .positional_count = record.positional_count,
        .default_functions = defaults,
    }, null, span);
    return context.define(.{ .op = .make_record, .a = index, .b = inputs.len }, inputs, .record(index), span);
}

fn compileBoundArguments(context: *Context, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, parameters: arguments.Parameters, refinement: ?*inference.Result, span: Span) anyerror!Context.Window {
    const args = call.args[skip..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[skip..];
    var order = try ArgumentOrder.init(context, parameters, .declaration, args, labels);
    return order.compile(context, call.name, args, refinement, span);
}

/// Resolve supplied slots once, before an expansion decides which defaults
/// need program storage. Report a bad label only after evaluating its prefix.
pub const ArgumentOrder = struct {
    binding: arguments.Binding(void),
    defaults: Defaults,
    slots: std.ArrayList(u32) = .empty,
    failure: ?struct { err: SupplyError, label: ?[]const u8 } = null,

    pub fn init(context: *Context, parameters: arguments.Parameters, defaults: Defaults, args: []const *ast.Expr, labels: []const ?[]const u8) !ArgumentOrder {
        const scratch = context.localAllocator();
        var order: ArgumentOrder = .{ .binding = try .init(scratch, parameters, &.{}, args.len, labels), .defaults = defaults };
        for (args, 0..) |argument, i| {
            const label = if (labels.len == 0) null else labels[i];
            const slot = order.binding.supply(label, {}) catch |err| {
                order.failure = .{ .err = err, .label = label };
                break;
            };
            try order.slots.append(scratch, try context.compiler.narrow(slot, argument.span));
        }
        return order;
    }

    pub fn compile(order: *ArgumentOrder, context: *Context, name: []const u8, args: []const *ast.Expr, refinement: ?*inference.Result, span: Span) anyerror!Context.Window {
        const binding = order.binding;
        var inputs = context.window();
        for (args[0..order.slots.items.len], order.slots.items) |argument, slot| {
            const expected = binding.params.kind(slot);
            inputs.append(try inference.argument(context, argument, expected, slot, refinement));
        }
        if (order.failure) |bad| return supplyError(context.compiler, bad.err, bad.label, name, args[order.slots.items.len].span);
        return emitMissingAndPermute(context.compiler, context, void, binding.slots[0..binding.count], &order.slots, inputs, binding.params, order.defaults, name, span);
    }
};

fn compileArguments(self: *Compiler, context: *Context, name: []const u8, args: []const *ast.Expr, fixed: []const Type, minimum: usize, variadic: ?Type, refinement: ?*inference.Result, span: Span) anyerror!Context.Window {
    const count = args.len;
    if (count < minimum or (variadic == null and count > fixed.len)) {
        if (variadic != null) return self.fail(span, "function '{s}' expects at least {d} arguments, found {d}", .{ name, minimum, count });
        if (minimum == fixed.len) return self.fail(span, "function '{s}' expects {d} arguments, found {d}", .{ name, minimum, count });
        return self.fail(span, "function '{s}' expects {d}..{d} arguments, found {d}", .{ name, minimum, fixed.len, count });
    }
    var inputs = context.window();
    for (args, 0..) |argument, i| {
        const kind = bc.types.ParameterSlot.resolve(fixed, variadic, null, i).?.kind;
        inputs.append(try inference.argument(context, argument, kind, i, refinement));
    }
    return inputs;
}

const Call = @FieldType(@FieldType(ast.Expr, "value"), "call");
const Resolution = union(enum) {
    partial,
    value: @import("symbols.zig").Binding,
    shadowed,
    named: struct { callee: CallableTarget, skip: usize = 0 },
};

/// Resolve the lexical identity before asking for types. Loop effects and
/// ordinary lowering must agree about both shadowing and namespace calls.
fn resolve(self: *Compiler, context: *Context, call: Call, span: Span) error{LanguageError}!Resolution {
    if (call.qualified) |name| return .{ .named = .{ .callee = try modules.qualifiedTarget(self, name.*) } };
    if (call.dot and std.mem.eql(u8, call.name, "with")) return .partial;
    if (call.dot and call.args.len != 0 and ungroup(call.args[0]).value == .name) {
        if (modules.defaultNamespace(self, context, ungroup(call.args[0]).value.name, span)) |native| {
            const signature = builtin.namespaceLookup(native, call.name) orelse return self.fail(span, "{s} has no function '{s}'", .{ native.name(), call.name });
            return .{ .named = .{ .callee = .{ .target = .{ .builtin = signature.id } }, .skip = 1 } };
        }
    }
    if (call.dot and call.args.len != 0) if (modules.moduleExpression(self, call.args[0])) |module_index| {
        const exposed = try modules.importedExport(self, module_index, call.name, span);
        return .{ .named = .{ .callee = .{ .module = module_index, .initializer = modules.moduleInitializer(self, call.args[0]), .target = exposed.target }, .skip = 1 } };
    };
    const scoped_call = self.environment.unit.resolverAt(span.start).callable(self.environment.unit.scopeAt(span.start), call.name);
    if (context.lookup(call.name, span)) |binding| return .{ .value = binding };
    if (scoped_call.shadowed or context.inserted(call.name, span, null) != null) return .shadowed;
    const target = (if (scoped_call.namespace) |owner| modules.namespaceCallTarget(self, owner, call.name) else modules.callTarget(self, call.name, scoped_call.member)) orelse {
        if (scoped_call.namespace != null) return self.fail(span, "module namespace '{s}' is not callable", .{call.name});
        if (scoped_call.member != null) return self.fail(span, "struct declarations must be at script top level", .{});
        return self.fail(span, "unknown function '{s}'; import its module before calling it", .{call.name});
    };
    var callee: CallableTarget = .{ .target = target, .module = scoped_call.namespace, .initializer = scoped_call.namespace_initializer };
    if (scoped_call.member) |member| if (member.module != self.environment.module_index) {
        callee.module = member.module;
        callee.initializer = member.initializer;
    };
    return .{ .named = .{ .callee = callee } };
}

/// A loop head can use existing contracts, never the inferred type of a
/// not-yet-visited expression. Unknown values may always be callable.
fn mayInvoke(context: *Context, callbacks: builtin.Callbacks, slot: usize, expr: *ast.Expr) !bool {
    if (!callbacks.mayInvoke(slot, .any)) return false;
    switch (expr.value) {
        .integer, .float, .quantity, .boolean, .none, .string, .vector, .dict, .list => return false,
        .name => |name| if (context.lookup(name, expr.span)) |binding| return inference.mayInvokeBinding(context, binding, expr.span),
        .unary, .binary => if (@import("operators.zig").fixedResult(expr)) |kind| return builtin.Callbacks.callable(kind),
        .call => |call| {
            const callee = resolve(context.compiler, context, call, expr.span) catch return false;
            if (callee == .named and callee.named.callee.target == .builtin)
                return callbacks.mayInvoke(slot, builtin.signatures[@backingInt(callee.named.callee.target.builtin)].result);
        },
        else => {},
    }
    return true;
}

pub fn invalidatesGlobals(context: *Context, call: Call, span: Span) !bool {
    const self = context.compiler;
    // An invalid target cannot run. Ordinary lowering reports it in
    // source order. A binding shadowed at the loop head may still call.
    return switch (resolve(self, context, call, span) catch return false) {
        .partial => false,
        .value, .shadowed => true,
        .named => |named| switch (named.callee.target) {
            .builtin => |id| blk: {
                const callbacks = builtin.Callbacks.of(id);
                if (callbacks.mask == 0) break :blk false;
                const args = call.args[named.skip..];
                const signature = builtin.signature(id);
                const slots = if (call.argument_names.len != 0) ordered: {
                    const order = try ArgumentOrder.init(context, .native(signature), .declaration, args, call.argument_names[named.skip..]);
                    if (order.failure != null) break :blk false;
                    for (order.binding.slots[0..order.binding.count], 0..) |slot, i|
                        if (slot == .empty and order.binding.params.missing(i) == .required) break :blk false;
                    break :ordered order.slots.items;
                } else if (signature.acceptsPositionalCount(args.len)) null else break :blk false;
                for (args, 0..) |arg, i| {
                    const slot = if (slots) |order| order[i] else i;
                    if (try mayInvoke(context, callbacks, slot, ungroup(arg))) break :blk true;
                }
                break :blk false;
            },
            // Constructing a record is pure. Each omitted field, on the
            // other hand, will be supplied by a call to its default.
            .record => |index| call.args.len - named.skip < (try declarations.record(self, index, span, true)).fields.len,
            else => true,
        },
    };
}

pub fn compileCallExpression(self: *Compiler, context: *Context, call: Call, span: Span) anyerror!Context.Ref {
    switch (try resolve(self, context, call, span)) {
        .partial => return function_values.compileWithCall(self, context, call, span),
        .shadowed => return self.fail(span, "binding '{s}' is not callable", .{call.name}),
        .value => |binding| {
            const callee = try context.load(try context.resolveBinding(binding, span, .read), span);
            if (!callee.kind.isCallable() and !callee.kind.is(.any)) return self.fail(span, "binding '{s}' is not callable", .{call.name});
            return function_values.callFunctionValue(self, context, callee, call, 0, span);
        },
        .named => |named| return compileResolvedCall(self, context, named.callee, call, named.skip, span),
    }
}
