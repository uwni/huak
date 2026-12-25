//! Indirect function-value calls (`call_value`) and `.with(...)` partial application.
const std = @import("std");
const ast = @import("../ast.zig");
const source = @import("../source.zig");
const bc = @import("../bytecode.zig");
const builtin = @import("../builtin.zig");
const function_types = @import("../function_types.zig");
const Type = bc.Type;
const Span = source.Span;
const Compiler = @import("Compiler.zig");
const Context = @import("Context.zig");
const expressions = @import("expressions.zig");
const lowering = @import("lowering.zig");
const modules = @import("modules.zig");
const calls = @import("calls.zig");
const template_calls = @import("template_calls.zig");
const CallTarget = modules.CallTarget;

pub fn functionValue(self: *Compiler, context: *Context, target: CallTarget, expected: ?Type, span: Span) anyerror!Type {
    switch (target) {
        .function => |index| {
            if (index >= self.function_base) try lowering.ensureConcreteFunctionCompiled(self, index - self.function_base, span);
            try context.constant(.{ .function = .{ .bytecode = index } }, span);
            const sig = try function_types.fromBytecode(self.build.syntax_allocator, calls.callFunction(self, index));
            return Type.functionSignature(try self.internFunctionType(sig));
        },
        .builtin => |id| {
            try context.constant(.{ .function = .{ .native = @backingInt(id) } }, span);
            const sig = try function_types.fromBuiltin(self.build.syntax_allocator, builtin.signature(id));
            return Type.functionSignature(try self.internFunctionType(sig));
        },
        .template => |template_id| {
            const name = self.build.templates.items[template_id].statement.value.function.name;
            if (expected) |exp| if (exp.unwrap().functionIndex()) |sig_id| {
                return template_calls.instantiateForExpected(self, context, template_id, sig_id, span);
            };
            return self.fail(span, "polymorphic function '{s}' cannot be used as a value without a target function type (for example 'f: fn(...) -> ... := {s}')", .{ name, name });
        },
        else => return self.fail(span, "only functions can be used as callable values", .{}),
    }
}

pub fn callFunctionValue(self: *Compiler, context: *Context, callee_type: Type, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, span: Span) anyerror!Type {
    const sig_id = callee_type.functionIndex() orelse return dynamicCall(self, context, call, skip, span);
    const sig = self.build.function_types.items[sig_id];
    const args = call.args[skip..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[skip..];

    var pos_seen: usize = 0;
    const named_supplied = try self.build.syntax_allocator.alloc(bool, sig.namedParams().len);
    @memset(named_supplied, false);

    for (args, 0..) |arg, i| {
        const label = if (labels.len == 0) null else labels[i];
        if (label) |l| {
            var matched: ?usize = null;
            for (sig.namedParams(), 0..) |np, ni| {
                if (np.name) |n| if (std.mem.eql(u8, n, l)) {
                    matched = ni;
                    break;
                };
            }
            const ni = matched orelse return self.fail(arg.span, "unknown named argument '{s}' for '{s}'", .{ l, call.name });
            if (named_supplied[ni]) return self.fail(arg.span, "argument '{s}' supplied more than once", .{l});
            named_supplied[ni] = true;
            const exp_kind = sig.namedParams()[ni].kind;
            const actual = try expressions.compileExpressionWithExpected(self, context, arg, exp_kind);
            try self.require(exp_kind, actual, arg.span);
        } else {
            if (pos_seen >= sig.positional_count and sig.variadic == null)
                return self.fail(arg.span, "too many positional arguments for '{s}'", .{call.name});
            const exp_kind = if (pos_seen < sig.positional_count) sig.params[pos_seen].kind else sig.variadic.?;
            pos_seen += 1;
            const actual = try expressions.compileExpressionWithExpected(self, context, arg, exp_kind);
            try self.require(exp_kind, actual, arg.span);
        }
    }
    const min_pos = sig.requiredPositionalCount();
    if (pos_seen < min_pos)
        return self.fail(span, "function '{s}' expects at least {d} positional arguments, found {d}", .{ call.name, min_pos, pos_seen });
    for (sig.namedParams(), named_supplied) |np, supplied| {
        if (!np.optional and !supplied)
            return self.fail(span, "missing required named argument '{s}' for '{s}'", .{ np.name.?, call.name });
    }

    _ = try context.emit(.call_value, try calls.callNames(self, call.argument_names, skip, span), try self.narrow(args.len, span), span);
    // Coerce covariant indirect return values (e.g. int -> float) via a typed local slot.
    const res_base = sig.result.unwrap();
    if (res_base.is(.number) or res_base.is(.length) or res_base.is(.angle)) {
        const tmp = try context.temporary(sig.result, span);
        _ = try context.emit(.store_local, tmp, 0, span);
        _ = try context.emit(.load_local, tmp, 0, span);
    }
    return sig.result;
}

pub fn compileWithCall(self: *Compiler, context: *Context, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), span: Span) anyerror!Type {
    if (try template_calls.resolveTemplateReceiver(self, context, call.args[0])) |template_id| {
        return template_calls.compileTemplateWith(self, context, template_id, call, span);
    }
    const receiver_type = try expressions.compileExpression(self, context, call.args[0]);
    try self.require(.function, receiver_type, call.args[0].span);
    const args = call.args[1..];
    const labels = if (call.argument_names.len == 0) &.{} else call.argument_names[1..];
    const sig_id = receiver_type.functionIndex() orelse {
        for (args) |arg| _ = try expressions.compileExpression(self, context, arg);
        _ = try context.emit(.bind_function, try calls.callNames(self, call.argument_names, 1, span), try self.narrow(args.len, span), span);
        return .function;
    };
    const sig = self.build.function_types.items[sig_id];
    var pos_seen: usize = 0;
    var bound_named: std.ArrayList([]const u8) = .empty;
    for (args, 0..) |arg, i| {
        const label = if (labels.len == 0) null else labels[i];
        if (label) |l| {
            const np = sig.findNamed(l) orelse return self.fail(arg.span, "unknown named argument '{s}' for '.with'", .{l});
            for (bound_named.items) |prev| if (std.mem.eql(u8, prev, l))
                return self.fail(arg.span, "argument '{s}' supplied more than once", .{l});
            try bound_named.append(self.build.syntax_allocator, l);
            const actual = try expressions.compileExpressionWithExpected(self, context, arg, np.kind);
            try self.require(np.kind, actual, arg.span);
        } else {
            if (pos_seen >= sig.positional_count and sig.variadic == null)
                return self.fail(arg.span, "too many positional arguments for '.with'", .{});
            const exp_kind = if (pos_seen < sig.positional_count) sig.params[pos_seen].kind else sig.variadic.?;
            pos_seen += 1;
            const actual = try expressions.compileExpressionWithExpected(self, context, arg, exp_kind);
            try self.require(exp_kind, actual, arg.span);
        }
    }
    _ = try context.emit(.bind_function, try calls.callNames(self, call.argument_names, 1, span), try self.narrow(args.len, span), span);
    const remaining = try function_types.partialApply(self.build.syntax_allocator, sig, pos_seen, bound_named.items);
    return Type.functionSignature(try self.internFunctionType(remaining));
}

fn dynamicCall(self: *Compiler, context: *Context, call: @FieldType(@FieldType(ast.Expr, "value"), "call"), skip: usize, span: Span) !Type {
    for (call.args[skip..]) |arg| _ = try expressions.compileExpression(self, context, arg);
    _ = try context.emit(.call_value, try calls.callNames(self, call.argument_names, skip, span), try self.narrow(call.args.len - skip, span), span);
    return .any;
}
